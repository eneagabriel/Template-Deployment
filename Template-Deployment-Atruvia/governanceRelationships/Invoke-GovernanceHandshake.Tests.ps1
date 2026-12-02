#Requires -Modules Pester

BeforeAll {
    $script:HandshakePath = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-GovernanceHandshake.ps1'
    . $script:HandshakePath -GoverningTenantFqdn 'governing.example.com'

    $script:ConfigFolders = [System.Collections.Generic.List[string]]::new()
    $script:MasterId = '00000000-0000-0000-0000-0000000000a1'
    $script:MemberId = '00000000-0000-0000-0000-0000000000b2'
    $script:GraphCliClientId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'

    # Offline-Stubs der Engine-Cmdlets: kein Modul, kein Netzwerk. Funktionen haben Vorrang vor Cmdlets.
    $script:EngineStubNames = @(
        'New-AzureApiEngine'
        'Start-AzureApiEngine'
        'Stop-AzureApiEngine'
        'Remove-AzureApiEngine'
        'Connect-AzureApiEngine'
        'Invoke-AzureApiRequest'
        'Resolve-AzureTenantId'
    )

    # Die Offline-Nachbildung bleibt in einem eigenen Namespace; ein gleichnamiger Typ im AzureApiEngine-Namespace
    # würde die PowerShell-Typauflösung in demselben Prozess dauerhaft über die echte Assembly stellen.
    if (-not ('GovernanceHandshakeTests.AzureApiRetryPolicyConfig' -as [type])) {
        $stubTypes = @'
namespace GovernanceHandshakeTests {
    public class StatusCodeRule { public int FromStatusCode { get; set; } }
    public class AzureApiRetryPolicyConfig {
        public int DefaultMaxAttempts { get; set; } = 5;
        public System.Collections.Generic.List<StatusCodeRule> Rules { get; set; } = new System.Collections.Generic.List<StatusCodeRule>();
    }
}
'@
        Add-Type -TypeDefinition $stubTypes
    }

    function global:New-AzureApiEngine {
        [CmdletBinding()]
        param(
            [GovernanceHandshakeTests.AzureApiRetryPolicyConfig] $RetryPolicyConfig,
            [switch] $DisableBatch,
            $ValueFlattening,
            $PagingMode,
            [switch] $FullErrorSummary,
            $Concurrency
        )
    }
    function global:Start-AzureApiEngine { [CmdletBinding()] param($Engine) }
    function global:Stop-AzureApiEngine { [CmdletBinding()] param($Engine, $TimeoutSeconds) }
    function global:Remove-AzureApiEngine { [CmdletBinding()] param($Engine) }
    function global:Connect-AzureApiEngine {
        [CmdletBinding()]
        param($Engine, $TenantId, $ClientId, $Scopes, $RedirectUri, $LoginHint, [switch] $ForceAccountSelection)
    }
    function global:Invoke-AzureApiRequest {
        [CmdletBinding()]
        param($Engine, $TenantId, $Url, $Method, $Body, $Headers, $TimeoutSeconds)
    }
    function global:Resolve-AzureTenantId { [CmdletBinding()] param($Engine, $Tenant, $TimeoutSeconds) }

    function New-TestAccessToken {
        param([hashtable] $Claims)

        $encode = {
            param($Value)
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }

        return '{0}.{1}.{2}' -f (& $encode @{ alg = 'none'; typ = 'JWT' }), (& $encode $Claims), 'dGVzdC1zaWduYXR1cmU'
    }

    function New-TestClaims {
        param(
            [string] $TenantId = $script:MemberId,
            [string] $Account = 'admin@member.example.com',
            [string[]] $Scopes = @('User.Read'),
            [string] $IdType = '',
            [string[]] $Wids = @(),
            [object] $IssuedAt = [datetime]::UtcNow.AddMinutes(-5),
            [object] $Expires = [datetime]::UtcNow.AddHours(1),
            [string] $HomeTenantId = '',
            [string] $ObjectId = '00000000-0000-0000-0000-0000000000aa',
            [string] $ClientAppId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        )

        return [pscustomobject]@{
            TenantId     = $TenantId
            HomeTenantId = if ($HomeTenantId) { $HomeTenantId } else { $TenantId }
            Account      = $Account
            PreferredUsername = $Account
            ObjectId     = $ObjectId
            ClientAppId  = $ClientAppId
            Scopes       = [string[]] $Scopes
            Wids         = [string[]] $Wids
            IdType       = $IdType
            IsDelegated  = ($Scopes.Count -gt 0) -and ($IdType -ne 'app')
            IssuedAt     = $IssuedAt
            Expires      = $Expires
        }
    }

    function New-FakeEngine {
        param(
            [string] $Token = '',
            [string] $EntryTenantId = ''
        )

        $msal = [pscustomobject]@{
            Token         = $Token
            EntryTenantId = $EntryTenantId
            Calls         = [System.Collections.Generic.List[object]]::new()
        }
        $msal | Add-Member -MemberType ScriptMethod -Name AcquireInteractiveAsync -Value {
            param($TenantId, $Scopes, $ClientId, $RedirectUri, $LoginHint, $CancellationToken)

            $this.Calls.Add([pscustomobject]@{ TenantId = $TenantId; Scopes = $Scopes; ClientId = $ClientId; RedirectUri = $RedirectUri; LoginHint = $LoginHint })
            $entry = $null

            if ($this.Token) {
                $entry = [pscustomobject]@{
                    Token     = $this.Token
                    TenantId  = $this.EntryTenantId
                    ExpiresAt = [datetimeoffset]::UtcNow.AddHours(1)
                }
            }

            return [System.Threading.Tasks.Task]::FromResult([object] $entry)
        }

        $engine = [pscustomobject]@{
            Msal   = $msal
            Stored = [System.Collections.Generic.List[object]]::new()
        }
        $engine | Add-Member -MemberType ScriptMethod -Name SetTokenForTenantAndScope -Value {
            param($TenantId, $Scope, $Entry)

            $this.Stored.Add([pscustomobject]@{ TenantId = $TenantId; Scope = $Scope; Entry = $Entry })
        }

        return $engine
    }

    function New-TestResult {
        param(
            [int] $StatusCode = 200,
            [object] $Body = $null,
            [string] $ErrorText = '',
            [hashtable] $Headers = @{}
        )

        return [pscustomobject]@{
            Success    = ($StatusCode -ge 200 -and $StatusCode -lt 300)
            StatusCode = $StatusCode
            Body       = $Body
            Error      = $ErrorText
            Headers    = $Headers
        }
    }

    function New-TestSession {
        param(
            [ValidateSet('Master', 'Member')]
            [string] $Kind = 'Member',
            [string[]] $Scopes = @('User.Read', 'TenantGovernance-Invitation.ReadWrite.All'),
            [object] $Engine = $null
        )

        $sessionParameters = @{
            Kind              = $Kind
            Engine            = if ($null -ne $Engine) { $Engine } else { New-FakeEngine }
            TenantFqdn        = "$($Kind.ToLowerInvariant()).example.com"
            TenantId          = if ($Kind -eq 'Master') { $script:MasterId } else { $script:MemberId }
            RequiredScopes    = $Scopes
            ForbiddenTenantId = if ($Kind -eq 'Member') { $script:MasterId } else { '' }
        }

        return New-GovernanceSession @sessionParameters
    }

    # Die Rollen-IDs der Tests sind bewusst erfundene GUIDs: Das Skript darf Rollen nur über den Anzeigenamen finden.
    $script:TgaName = 'Tenant Governance Administrator'
    $script:GaName = 'Global Administrator'
    $script:RaName = 'Tenant Governance Relationship Administrator'
    $script:TgaId = 'aaaaaaaa-0000-4000-8000-000000000001'
    $script:GaId = 'aaaaaaaa-0000-4000-8000-000000000002'
    $script:RaId = 'aaaaaaaa-0000-4000-8000-000000000003'
    $script:PrincipalId = '00000000-0000-0000-0000-0000000000e5'

    # Ein Skriptlauf (& Skript) hat einen eigenen Skriptbereich: Die $script:-Variablen dieser Datei sind dort nicht sichtbar.
    # Die Attrappen und Hilfsfunktionen, die das laufende Skript aufruft, lesen ihre Werte deshalb aus dieser globalen Tabelle.
    $global:HandshakeTest = @{
        MasterId    = $script:MasterId
        TgaName     = $script:TgaName
        GaName      = $script:GaName
        RaName      = $script:RaName
        TgaId       = $script:TgaId
        GaId        = $script:GaId
        RaId        = $script:RaId
        PrincipalId = $script:PrincipalId
        World       = $null
        LeakedToken = ''
        # Die Antwort von Graph auf /me und die PIM-Abfragen für ein Konto ohne Benutzerobjekt im Tenant (HTTP 400).
        NoUserObjectMessage = 'Current authenticated context is not valid for this request. This occurs when a request is made to an endpoint that requires a signed-in user. For example, /me requires a signed-in user.'
    }

    function Get-TestRole {
        param([ValidateSet('TGA', 'GA', 'RA')] [string] $Key)

        if ($Key -eq 'TGA') {
            return [pscustomobject]@{ Name = $script:TgaName; Id = $script:TgaId }
        }

        if ($Key -eq 'RA') {
            return [pscustomobject]@{ Name = $script:RaName; Id = $script:RaId }
        }

        return [pscustomobject]@{ Name = $script:GaName; Id = $script:GaId }
    }

    function New-TestInstance {
        param(
            [Parameter(Mandatory)]
            [string] $RoleName,

            [Parameter(Mandatory)]
            [string] $RoleId,

            [AllowNull()]
            [object] $End = $null,

            [object] $Start = [datetime]::UtcNow.AddHours(-1),

            [string] $Scope = '/',

            [AllowNull()]
            [object] $AssignmentType = 'Activated'
        )

        $instance = [pscustomobject]@{
            id               = [guid]::NewGuid().ToString()
            principalId      = $global:HandshakeTest.PrincipalId
            directoryScopeId = $Scope
            roleDefinitionId = $RoleId
            memberType       = 'Direct'
            startDateTime    = ([datetime] $Start).ToUniversalTime().ToString('o')
            endDateTime      = if ($null -eq $End) { $null } else { ([datetime] $End).ToUniversalTime().ToString('o') }
            roleDefinition   = [pscustomobject]@{ id = $RoleId; displayName = $RoleName }
        }

        # Eine Instanz ohne assignmentType gibt es in den Tests über -AssignmentType $null (das Feld fehlt dann ganz).
        if ($null -ne $AssignmentType) {
            $instance | Add-Member -MemberType NoteProperty -Name assignmentType -Value $AssignmentType
        }

        return $instance
    }

    function New-TestRoleInstances {
        param(
            [string[]] $Role = @(),
            [AllowNull()]
            [object] $End = [datetime]::UtcNow.AddHours(1)
        )

        foreach ($key in $Role) {
            $definition = Get-TestRole -Key $key
            New-TestInstance -RoleName $definition.Name -RoleId $definition.Id -End $End
        }
    }

    # HomeTenantId: der Tenant des Kontos laut Claim idp (ein Konto aus dem Master trägt im Member-Token den idp des Masters).
    function New-SignInToken {
        param(
            [string] $TenantId = $script:MemberId,
            [string] $Account = 'admin@member.example.com',
            [string[]] $Scopes = @('User.Read', 'TenantGovernance-Invitation.ReadWrite.All'),
            [string[]] $Wids = @(),
            [int] $ValidMinutes = 60,
            [string] $HomeTenantId = '',
            [string] $ObjectId = '00000000-0000-0000-0000-0000000000aa',
            [string] $ClientAppId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        )

        $now = [DateTimeOffset]::UtcNow
        $claims = @{
            tid  = $TenantId
            upn  = $Account
            preferred_username = $Account
            oid  = $ObjectId
            azp  = $ClientAppId
            scp  = ($Scopes -join ' ')
            wids = $Wids
            iat  = $now.ToUnixTimeSeconds()
            exp  = $now.AddMinutes($ValidMinutes).ToUnixTimeSeconds()
        }

        if ($HomeTenantId) {
            $claims['idp'] = "https://sts.windows.net/$HomeTenantId/"
        }

        return New-TestAccessToken -Claims $claims
    }

    # Eine Sitzung so, wie sie nach Connect-GovernanceTenant aussieht (erste Anmeldung erfolgt).
    function New-ConnectedSession {
        param(
            [ValidateSet('Master', 'Member')]
            [string] $Kind,

            [string[]] $Wids = @(),
            [object] $Engine = $null,
            [object] $IssuedAt = [datetime]::UtcNow.AddMinutes(-5),
            [object] $Expires = [datetime]::UtcNow.AddHours(1),
            [string] $HomeTenantId = ''
        )

        $session = New-TestSession -Kind $Kind -Engine $Engine
        $session.Account = "admin@$($Kind.ToLowerInvariant()).example.com"
        $claimParameters = @{
            TenantId     = $session.TenantId
            Account      = $session.Account
            Scopes       = $session.RequiredScopes
            Wids         = $Wids
            IssuedAt     = $IssuedAt
            Expires      = $Expires
            HomeTenantId = $HomeTenantId
        }
        $session.Claims = New-TestClaims @claimParameters
        $session.SignInCount = 1

        return $session
    }

    # Zustand der Tenant-Rollen für die Graph-Attrappe unten; jeder Aufruf der Engine wird in $script:Calls vermerkt.
    # Aktivierung: ActiveAfterActivation sind die Zuweisungen, die nach selfActivate sichtbar werden. Ist TenantDefaultMinutes
    # größer als 0, legt der Tenant sie selbst an: Beginn jetzt, Ende nach der angeforderten Dauer oder, wenn der Request keine
    # Dauer enthält (kein scheduleInfo), nach TenantDefaultMinutes. DurationRefusal: Der Tenant lehnt einen Request ohne Dauer
    # mit diesem Text ab (HTTP 400; DurationRefusalStatus ändert den Status). MaximumMinutes: Der Tenant lehnt eine längere
    # angeforderte Dauer mit HTTP 400 (ExpirationRule) ab. DeactivationError und ActivationError lassen selfDeactivate
    # bzw. selfActivate mit HTTP 400 scheitern. DeactivationLagReads: so viele Leseprobes sehen die Zuweisung nach
    # selfDeactivate noch; DeactivationIneffective: sie verschwindet nie. NoUserObject: Das Konto hat im Tenant kein
    # Benutzerobjekt (ein Master-Konto per Delegation); /me, die PIM-Abfragen und selfActivate antworten mit HTTP 400.
    function Set-RoleScenario {
        param(
            [object[]] $Active = @(),
            [object[]] $Eligible = @(),
            [object[]] $ActiveAfterActivation = @(),
            [int[]] $GovernanceStatus = @(200),
            [string] $ActivationStatus = 'Provisioned',
            [switch] $ActivationAlreadyExists,
            [int] $TenantDefaultMinutes = 0,
            [string] $DurationRefusal = '',
            [int] $DurationRefusalStatus = 400,
            [int] $MaximumMinutes = 0,
            [string] $DeactivationError = '',
            [string] $ActivationError = '',
            [int] $DeactivationLagReads = 0,
            [switch] $DeactivationIneffective,
            [switch] $NoUserObject,
            [switch] $ScalarPimValue
        )

        $script:Scenario = [pscustomobject]@{
            Active                  = @($Active)
            Eligible                = @($Eligible)
            ActiveAfterActivation   = @($ActiveAfterActivation)
            GovernanceStatus        = @($GovernanceStatus)
            ActivationStatus        = $ActivationStatus
            ActivationAlreadyExists = [bool] $ActivationAlreadyExists
            TenantDefaultMinutes    = $TenantDefaultMinutes
            DurationRefusal         = $DurationRefusal
            DurationRefusalStatus   = $DurationRefusalStatus
            MaximumMinutes          = $MaximumMinutes
            DeactivationError       = $DeactivationError
            ActivationError         = $ActivationError
            DeactivationLagReads    = $DeactivationLagReads
            DeactivationIneffective = [bool] $DeactivationIneffective
            NoUserObject            = [bool] $NoUserObject
            ScalarPimValue          = [bool] $ScalarPimValue
        }
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Activated = $false
        $script:Deactivated = $false
        $script:Granted = [System.Collections.Generic.List[object]]::new()
        $script:DeactivationReads = 0
        $script:GovernanceReads = 0
    }

    function Get-ScenarioResponse {
        param(
            [string] $Method,
            [string] $Url,
            [string] $TenantId,
            [object] $Body
        )

        $script:Calls.Add([pscustomobject]@{ Method = $Method; Url = $Url; TenantId = $TenantId; Body = $Body })

        $isPimCall = ($Url -match '/v1\.0/me\?') -or
            ($Url -match 'roleAssignmentScheduleInstances|roleEligibilityScheduleInstances') -or
            ($Url -match 'roleAssignmentScheduleRequests' -and $Method -eq 'POST')

        if ($script:Scenario.NoUserObject -and $isPimCall) {
            $noUser = [pscustomobject]@{ error = [pscustomobject]@{ code = 'Request_BadRequest'; message = $global:HandshakeTest.NoUserObjectMessage } }

            return New-TestResult -StatusCode 400 -Body $noUser
        }

        if ($Url -match '/v1\.0/me\?') {
            return New-TestResult -Body ([pscustomobject]@{ id = $script:PrincipalId; userPrincipalName = 'admin@example.com' })
        }

        if ($Url -match 'roleAssignmentScheduleInstances') {
            $items = @($script:Scenario.Active)

            if ($script:Deactivated -and -not $script:Scenario.DeactivationIneffective) {
                if ($script:DeactivationReads -lt $script:Scenario.DeactivationLagReads) {
                    $script:DeactivationReads++
                }
                else {
                    $items = @()
                }
            }

            if ($script:Activated) {
                $items += @($script:Scenario.ActiveAfterActivation)
                $items += @($script:Granted)
            }

            $value = if ($script:Scenario.ScalarPimValue -and $items.Count -eq 1) { $items[0] } else { $items }

            return New-TestResult -Body ([pscustomobject]@{ value = $value })
        }

        if ($Url -match 'roleEligibilityScheduleInstances') {
            $items = @($script:Scenario.Eligible)
            $value = if ($script:Scenario.ScalarPimValue -and $items.Count -eq 1) { $items[0] } else { $items }

            return New-TestResult -Body ([pscustomobject]@{ value = $value })
        }

        if ($Url -match 'roleAssignmentScheduleRequests' -and $Method -eq 'POST') {
            $request = $Body | ConvertFrom-Json

            if ($request.action -eq 'selfDeactivate') {
                if ($script:Scenario.DeactivationError) {
                    $refused = [pscustomobject]@{ error = [pscustomobject]@{ code = 'RoleAssignmentRequestFailed'; message = $script:Scenario.DeactivationError } }

                    return New-TestResult -StatusCode 400 -Body $refused
                }

                $script:Deactivated = $true

                return New-TestResult -StatusCode 201 -Body ([pscustomobject]@{ id = 'request-deactivate'; status = 'Revoked' })
            }

            # Die angeforderte Dauer; $null, wenn der Request keine eigene Dauer enthält (kein scheduleInfo).
            $requested = $null

            if ($null -ne $request.PSObject.Properties['scheduleInfo'] -and $null -ne $request.scheduleInfo) {
                $requested = [System.Xml.XmlConvert]::ToTimeSpan($request.scheduleInfo.expiration.duration)
            }

            if ($null -eq $requested -and $script:Scenario.DurationRefusal) {
                $refused = [pscustomobject]@{ error = [pscustomobject]@{ code = 'RoleAssignmentRequestPolicyValidationFailed'; message = $script:Scenario.DurationRefusal } }

                return New-TestResult -StatusCode $script:Scenario.DurationRefusalStatus -Body $refused
            }

            if ($null -ne $requested -and $script:Scenario.MaximumMinutes -gt 0 -and $requested.TotalMinutes -gt $script:Scenario.MaximumMinutes) {
                $refused = [pscustomobject]@{ error = [pscustomobject]@{ code = 'RoleAssignmentRequestPolicyValidationFailed'; message = 'The following policy rules failed: ["ExpirationRule"]' } }

                return New-TestResult -StatusCode 400 -Body $refused
            }

            if ($script:Scenario.ActivationError) {
                $refused = [pscustomobject]@{ error = [pscustomobject]@{ code = 'RoleAssignmentRequestPolicyValidationFailed'; message = $script:Scenario.ActivationError } }

                return New-TestResult -StatusCode 400 -Body $refused
            }

            $script:Activated = $true

            if ($script:Scenario.ActivationAlreadyExists) {
                $exists = [pscustomobject]@{ error = [pscustomobject]@{ code = 'RoleAssignmentExists'; message = 'The Role assignment already exists.' } }

                return New-TestResult -StatusCode 400 -Body $exists
            }

            if ($script:Scenario.TenantDefaultMinutes -gt 0) {
                $grant = if ($null -ne $requested) { $requested } else { [TimeSpan]::FromMinutes($script:Scenario.TenantDefaultMinutes) }
                $roleName = switch ($request.roleDefinitionId) {
                    $script:TgaId { $script:TgaName }
                    $script:RaId { $script:RaName }
                    default { $script:GaName }
                }
                $granted = New-TestInstance -RoleName $roleName -RoleId $request.roleDefinitionId -Start ([datetime]::UtcNow) -End ([datetime]::UtcNow + $grant)
                $script:Granted.Add($granted)
            }

            return New-TestResult -StatusCode 201 -Body ([pscustomobject]@{ id = 'request-1'; status = $script:Scenario.ActivationStatus })
        }

        if ($Url -match '/tenantGovernance/') {
            $index = [Math]::Min($script:GovernanceReads, $script:Scenario.GovernanceStatus.Count - 1)
            $status = $script:Scenario.GovernanceStatus[$index]
            $script:GovernanceReads++

            if ($status -eq 200) {
                return New-TestResult -Body ([pscustomobject]@{ value = @() })
            }

            if ($status -eq 0) {
                return New-TestResult -StatusCode 0 -ErrorText "Circuit breaker is open for [$TenantId] / Graph."
            }

            $denied = [pscustomobject]@{ error = [pscustomobject]@{ code = 'Authorization_RequestDenied'; message = 'Insufficient privileges' } }

            return New-TestResult -StatusCode $status -Body $denied
        }

        return New-TestResult -StatusCode 404
    }

    # Ein Graph-Fehler, wie Invoke-Graph ihn auslöst (ErrorRecord mit vermerktem Statuscode).
    function New-TestGraphError {
        param(
            [Parameter(Mandatory)]
            [int] $StatusCode,

            [string] $Code = 'Authorization_RequestDenied',

            [string] $Message = 'Insufficient privileges'
        )

        $record = New-GraphHttpErrorRecord -StatusCode $StatusCode -Code $Code -Message $Message
        $record.Exception.Data['GraphStatusCode'] = $StatusCode

        return $record
    }

    # ------------------------------------------------------------------------------------------------
    # Simulierte Tenants für die Abläufe: Rollen, Tokens, Beziehungen und Einladungen hinter den Attrappen
    # der Engine. Das Graph-Verhalten folgt dem Claim wids des Tokens, das die Engine für den Tenant hält.
    # ------------------------------------------------------------------------------------------------

    function New-TestMemberId {
        param([int] $Number)

        return '00000000-0000-0000-0000-{0:x12}' -f (0xb00 + $Number)
    }

    function New-WorldToken {
        param(
            [Parameter(Mandatory)]
            [object] $Tenant,

            [switch] $Second
        )

        $mode = if ($Second) { $Tenant.SecondSignIn } else { $Tenant.SignIn }

        if ($mode -eq 'NoToken') {
            return $null
        }

        $now = [datetime]::UtcNow
        $wids = @(
            $Tenant.Active |
                Where-Object { $null -eq $_.endDateTime -or (ConvertTo-UtcDateTime -Value $_.endDateTime) -gt $now } |
                ForEach-Object { $_.roleDefinitionId }
        )

        # Ein Master-Konto per Delegation: Die Rollen kommen über den Master und stehen im Token, nicht in PIM. Das Token
        # trägt den idp des Masters (OmitIdp lässt ihn weg).
        $homeTenantId = ''

        if ($Tenant.Delegated) {
            $roleIds = @{ TGA = $global:HandshakeTest.TgaId; GA = $global:HandshakeTest.GaId; RA = $global:HandshakeTest.RaId }
            $wids = @($Tenant.DelegatedRoles | ForEach-Object { $roleIds[$_] })
            $homeTenantId = if ($Tenant.OmitIdp) { '' } else { $global:HandshakeTest.MasterId }
        }

        if ($mode -eq 'NoRole' -or (-not $Second -and $Tenant.StaleFirstToken)) {
            $wids = @()
        }

        $account = if ($mode -eq 'OtherAccount') { "other@$($Tenant.Fqdn)" } else { $Tenant.Account }
        $tokenTenantId = if ($mode -eq 'OtherTenant') {
            '00000000-0000-0000-0000-0000000000c3'
        }
        elseif ($mode -eq 'MasterTenant') {
            $global:HandshakeTest.MasterId
        }
        else {
            $Tenant.Id
        }
        $tokenParameters = @{
            TenantId     = $tokenTenantId
            Account      = $account
            Scopes       = $Tenant.Scopes
            Wids         = $wids
            ValidMinutes = $Tenant.TokenMinutes
            HomeTenantId = $homeTenantId
        }

        return [pscustomobject]@{
            Token             = New-SignInToken @tokenParameters
            TenantId          = $tokenTenantId
            ExpiresAt         = [datetimeoffset]::UtcNow.AddMinutes($Tenant.TokenMinutes)
            UserPrincipalName = $account
        }
    }

    function New-TestWorld {
        $world = [pscustomobject]@{
            Tenants  = [System.Collections.Generic.List[object]]::new()
            Requests = [System.Collections.Generic.List[object]]::new()
            Events   = [System.Collections.Generic.List[string]]::new()
            Calls    = [System.Collections.Generic.List[object]]::new()
            Connects = [System.Collections.Generic.List[string]]::new()
            Sleeps   = [System.Collections.Generic.List[int]]::new()
            Engine   = $null
        }

        $msal = [pscustomobject]@{
            World = $world
            Cache = @{}
            Calls = [System.Collections.Generic.List[object]]::new()
        }
        $msal | Add-Member -MemberType ScriptMethod -Name AcquireInteractiveAsync -Value {
            param($TenantId, $Scopes, $ClientId, $RedirectUri, $LoginHint, $CancellationToken)

            $cached = $RedirectUri -is [System.Management.Automation.Language.NullString]
            $this.Calls.Add([pscustomobject]@{ TenantId = $TenantId; Cached = $cached; RedirectUri = $RedirectUri; LoginHint = $LoginHint })
            $tenant = $this.World.Tenants | Where-Object { $_.Id -eq $TenantId } | Select-Object -First 1
            $entry = $null

            if ($null -ne $tenant) {
                if ($cached) {
                    $entry = $this.Cache[$tenant.Id]
                }
                else {
                    $this.World.Events.Add("SIGNIN2 $($tenant.Kind)")
                    $entry = New-WorldToken -Tenant $tenant -Second
                }
            }

            return [System.Threading.Tasks.Task]::FromResult([object] $entry)
        }

        $engine = [pscustomobject]@{
            Msal   = $msal
            Tokens = @{}
            Stored = [System.Collections.Generic.List[object]]::new()
        }
        $engine | Add-Member -MemberType ScriptMethod -Name SetTokenForTenantAndScope -Value {
            param($TenantId, $Scope, $Entry)

            $this.Tokens[$TenantId] = $Entry
            $this.Stored.Add([pscustomobject]@{ TenantId = $TenantId; Scope = $Scope; Entry = $Entry })
        }
        $world.Engine = $engine

        return $world
    }

    function Add-TestTenant {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [Parameter(Mandatory)]
            [ValidateSet('Master', 'Member')]
            [string] $Kind,

            [Parameter(Mandatory)]
            [string] $Fqdn,

            [Parameter(Mandatory)]
            [string] $Id,

            [string[]] $Active = @(),

            [string[]] $Eligible = @(),

            [hashtable] $Option = @{}
        )

        $scopes = if ($Kind -eq 'Master') { $script:MasterRequiredScopes } else { $script:MemberRequiredScopes }
        $tenant = [pscustomobject]@{
            Kind                  = $Kind
            Fqdn                  = $Fqdn
            Id                    = $Id
            Account               = "admin@$Fqdn"
            Active                = [System.Collections.Generic.List[object]]::new()
            Eligible              = [System.Collections.Generic.List[object]]::new()
            PendingApproval       = $false
            StaleFirstToken       = $false
            SignIn                = 'Ok'
            SecondSignIn          = 'Ok'
            TokenMinutes          = 60
            Scopes                = [string[]] $scopes
            CanReceiveInvitations = $true
            PropagationReads      = 0
            Relationships         = [System.Collections.Generic.List[object]]::new()
            Invitations           = [System.Collections.Generic.List[object]]::new()
            Failures              = [System.Collections.Generic.List[object]]::new()
            PolicyTemplates       = [System.Collections.Generic.List[object]]::new()
            PolicyTemplatePageSize = 0
            # Phase 2: Requests und Beziehungen. Master: NewRelationships entstehen durch die Annahme (sichtbar erst nach
            # RelationshipPropagationReads Leseabfragen), Requests lehnt der Master mit 409 ab, wenn RefuseWhenRelationshipExists
            # gesetzt ist und schon eine aktive Beziehung zum Template besteht, und RequestsRejectV1 lässt v1.0 mit 400 scheitern.
            # Member: neue Requests sind erst nach RequestVisibilityReads Leseabfragen sichtbar.
            NewRelationships      = [System.Collections.Generic.List[object]]::new()
            RelationshipPropagationReads = 0
            RefuseWhenRelationshipExists = $false
            RequestsRejectV1      = $false
            RequestVisibilityReads = 0
            # Aktivierung ohne eigene Dauer (kein scheduleInfo): Der Tenant legt ActivationDefaultMinutes fest, oder er lehnt
            # den Request mit HTTP 400 und dem Text in DurationRefusal ab. MaximumActivationMinutes (0: ohne Grenze):
            # Eine längere angeforderte Dauer lehnt er mit HTTP 400 (ExpirationRule) ab.
            ActivationDefaultMinutes = 480
            DurationRefusal       = ''
            MaximumActivationMinutes = 0
            # Ein Master-Konto per Delegation (GDAP): kein Benutzerobjekt im Tenant. /me, die PIM-Abfragen und selfActivate
            # antworten mit HTTP 400; die Rollen in DelegatedRoles (TGA, GA) stehen im Claim wids, und das Token trägt den
            # idp des Masters (OmitIdp lässt ihn weg).
            Delegated             = $false
            DelegatedRoles        = @()
            OmitIdp               = $false
            # Beenden einer Beziehung (PATCH status = terminated im Member): Der Master zeigt sie nach dem PATCH erst nach
            # TerminationLagReads Leseabfragen als beendet (Propagation); PendingTerminations hält solche Beziehungen (nur Master).
            TerminationLagReads   = 0
            PendingTerminations   = [System.Collections.Generic.List[object]]::new()
        }

        foreach ($instance in @(New-TestRoleInstances -Role $Active)) {
            $tenant.Active.Add($instance)
        }

        foreach ($instance in @(New-TestRoleInstances -Role $Eligible)) {
            $tenant.Eligible.Add($instance)
        }

        foreach ($key in $Option.Keys) {
            $tenant.$key = $Option[$key]
        }

        $World.Tenants.Add($tenant)

        return $tenant
    }

    # -RoleTemplate: Rollen, die der Snapshot der Beziehung dem Master-Gruppen gewährt (je Eintrag id und name, wie Graph sie liefert).
    function Add-TestRelationship {
        param(
            [Parameter(Mandatory)]
            [object] $Master,

            [Parameter(Mandatory)]
            [object] $Member,

            [string] $Status = 'active',

            [string] $PolicyId = 'template-1',

            [object] $Version = $null,

            [string] $CreatedType = 'manual',

            [object[]] $RoleTemplate = @()
        )

        $snapshot = [pscustomobject]@{ policyId = $PolicyId; version = $Version }

        if ($RoleTemplate.Count -gt 0) {
            $assignments = @(
                foreach ($template in $RoleTemplate) {
                    [pscustomobject]@{
                        groupDisplayName = 'GDAP-Master-Gruppe'
                        roleTemplates    = @($template)
                        group            = [pscustomobject]@{ id = [guid]::NewGuid().ToString() }
                    }
                }
            )
            $snapshot | Add-Member -MemberType NoteProperty -Name delegatedAdministrationRoleAssignments -Value $assignments
        }

        $relationship = [pscustomobject]@{
            id                  = [guid]::NewGuid().ToString()
            governedTenantId    = $Member.Id
            governingTenantId   = $Master.Id
            governingTenantName = 'Master GmbH'
            status              = $Status
            createdType         = $CreatedType
            policySnapshot      = $snapshot
        }
        $Master.Relationships.Add($relationship)

        return $relationship
    }

    # Ein offener Request, der schon vor dem Lauf besteht (für beide Tenants sofort sichtbar).
    function Add-TestRequest {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [Parameter(Mandatory)]
            [object] $Master,

            [Parameter(Mandatory)]
            [object] $Member,

            [Parameter(Mandatory)]
            [string] $PolicyId,

            [object] $Version = 1,

            [string] $Status = 'pending',

            [double] $ExpiresInDays = 5
        )

        $payload = [pscustomobject]@{
            id                 = 'req-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
            governingTenantId  = $Master.Id
            governedTenantId   = $Member.Id
            status             = $Status
            requestDateTime    = [datetime]::UtcNow.AddHours(-1).ToString('o')
            expirationDateTime = [datetime]::UtcNow.AddDays($ExpiresInDays).ToString('o')
            policySnapshot     = [pscustomobject]@{
                policyId                               = $PolicyId
                version                                = $Version
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision     = @()
            }
        }
        $World.Requests.Add([pscustomobject]@{ Payload = $payload; MasterId = $Master.Id; MemberId = $Member.Id; MemberReadsLeft = 0 })

        return $payload
    }

    function Add-TestInvitation {
        param(
            [Parameter(Mandatory)]
            [object] $Master,

            [Parameter(Mandatory)]
            [object] $Member,

            [string] $Id = 'existing-1',

            [double] $ExpiresInDays = 5
        )

        $payload = [pscustomobject]@{
            id                  = $Id
            governingTenantId   = $Master.Id
            governedTenantId    = $Member.Id
            governingTenantName = 'Master GmbH'
            governedTenantName  = $Member.Fqdn
            createdDateTime     = [datetime]::UtcNow.AddDays(-1).ToString('o')
            expirationDateTime  = [datetime]::UtcNow.AddDays($ExpiresInDays).ToString('o')
        }
        $Member.Invitations.Add([pscustomobject]@{ Payload = $payload; governedTenantId = $Member.Id; ReadsLeft = 0 })
        $Master.Invitations.Add([pscustomobject]@{ Payload = $payload; governedTenantId = $Member.Id; ReadsLeft = 0 })

        return $payload
    }

    function Add-TestFailure {
        param(
            [Parameter(Mandatory)]
            [object] $Tenant,

            [Parameter(Mandatory)]
            [string] $Pattern,

            [Parameter(Mandatory)]
            [int] $Status,

            [string] $Method = '',

            [int] $Times = -1,

            [string] $Message = '',

            [int] $Skip = 0
        )

        $Tenant.Failures.Add([pscustomobject]@{ Pattern = $Pattern; Status = $Status; Method = $Method; Remaining = $Times; Message = $Message; Skip = $Skip })
    }

    # Ein Policy Template, wie Graph es liefert (version ist ein Text; die Listen sind JSON-Arrays).
    function New-RawTemplate {
        param(
            [Parameter(Mandatory)]
            [string] $Name,

            [string] $Id = '',

            [object] $Version = '1',

            [int] $Roles = 1,

            [int] $Applications = 0
        )

        $assignments = [System.Collections.Generic.List[object]]::new()
        $applicationList = [System.Collections.Generic.List[object]]::new()

        for ($number = 1; $number -le $Roles; $number++) {
            $assignments.Add([pscustomobject]@{
                    groupDisplayName = "GDAP-PIE-$number"
                    roleTemplates    = @([pscustomobject]@{ id = [guid]::NewGuid().ToString(); name = "Rolle $number" })
                    group            = [pscustomobject]@{ id = [guid]::NewGuid().ToString() }
                })
        }

        for ($number = 1; $number -le $Applications; $number++) {
            $applicationList.Add([pscustomobject]@{ appId = [guid]::NewGuid().ToString(); displayName = "App $number" })
        }

        return [pscustomobject]@{
            id                                     = if ($Id) { $Id } else { [guid]::NewGuid().ToString() }
            displayName                            = $Name
            description                            = ''
            version                                = $Version
            multiTenantApplicationsToProvision     = $applicationList.ToArray()
            delegatedAdministrationRoleAssignments = $assignments.ToArray()
        }
    }

    # Ein verwaltetes Template, wie Get-ManagedTemplate es liefert (Version als ganze Zahl).
    function New-ManagedTemplate {
        param(
            [Parameter(Mandatory)]
            [string] $Name,

            [string] $Id = '',

            [object] $Version = 3,

            [int] $Roles = 1,

            [int] $Applications = 0
        )

        $parts = [regex]::Match($Name, '-Tier(\d+)-(\d+)$')

        return [pscustomobject]@{
            Id               = if ($Id) { $Id } else { 'id-' + $Name.ToLowerInvariant() }
            DisplayName      = $Name
            Version          = $Version
            Tier             = [int] $parts.Groups[1].Value
            Part             = [int] $parts.Groups[2].Value
            RoleCount        = $Roles
            ApplicationCount = $Applications
        }
    }

    # Eine Beziehung, wie Graph sie liefert.
    function New-RawRelationship {
        param(
            [string] $Id = '',

            [Parameter(Mandatory)]
            [string] $PolicyId,

            [object] $Version = 3,

            [string] $Status = 'active',

            [string] $CreatedType = 'approvedByAdmin'
        )

        return [pscustomobject]@{
            id                = if ($Id) { $Id } else { 'rel-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
            governedTenantId  = $script:MemberId
            governingTenantId = $script:MasterId
            status            = $Status
            createdType       = $CreatedType
            policySnapshot    = [pscustomobject]@{ policyId = $PolicyId; version = $Version }
        }
    }

    # Ein Governance Request, wie Graph ihn liefert (Snapshot mit Rollenzuweisungen und Anwendungen).
    function New-RawRequest {
        param(
            [string] $Id = '',

            [Parameter(Mandatory)]
            [string] $PolicyId,

            [object] $Version = 3,

            [string] $Status = 'pending',

            [double] $ExpiresInDays = 5,

            [string] $Governing = $script:MasterId,

            [string] $Governed = $script:MemberId,

            [int] $Roles = 1,

            [int] $Applications = 0
        )

        $assignments = @(
            for ($number = 1; $number -le $Roles; $number++) {
                [pscustomobject]@{
                    roleTemplates = @([pscustomobject]@{ id = [guid]::NewGuid().ToString(); name = "Rolle $number" })
                    group         = [pscustomobject]@{ id = [guid]::NewGuid().ToString() }
                }
            }
        )
        $applicationList = @(
            for ($number = 1; $number -le $Applications; $number++) {
                [pscustomobject]@{ appId = [guid]::NewGuid().ToString(); displayName = "App $number" }
            }
        )

        return [pscustomobject]@{
            id                 = if ($Id) { $Id } else { 'req-' + [guid]::NewGuid().ToString('N').Substring(0, 8) }
            governingTenantId  = $Governing
            governedTenantId   = $Governed
            status             = $Status
            requestDateTime    = [datetime]::UtcNow.AddHours(-1).ToString('o')
            expirationDateTime = [datetime]::UtcNow.AddDays($ExpiresInDays).ToString('o')
            policySnapshot     = [pscustomobject]@{
                policyId                               = $PolicyId
                version                                = $Version
                delegatedAdministrationRoleAssignments = $assignments
                multiTenantApplicationsToProvision     = $applicationList
            }
        }
    }

    # Eine Konfigurationsdatei im Format von governanceRelationships.json; liefert den Pfad. Der Ordner wird am Ende gelöscht.
    function New-TestConfiguration {
        param(
            [string] $Master = 'master.example.com',

            [hashtable] $Group = @{}
        )

        $folder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('cfg-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $folder
        $script:ConfigFolders.Add($folder)
        $configuration = [ordered]@{
            iamStage                      = 'Test'
            governanceTenantPrimaryDomain = $Master
            governanceTenantId            = ''
        }

        foreach ($key in ($Group.Keys | Sort-Object)) {
            $configuration[$key] = @(
                foreach ($member in @($Group[$key])) {
                    if ($member -is [hashtable]) {
                        $entry = [ordered]@{
                            tenantPrimaryDomain = [string] $member.Domain
                            tenantId            = [string] $member.Id
                        }

                        if ($member.ContainsKey('Name')) {
                            $entry.memberName = [string] $member.Name
                        }

                        $entry
                    }
                    else {
                        [ordered]@{ tenantPrimaryDomain = [string] $member; tenantId = '' }
                    }
                }
            )
        }

        $path = Join-Path -Path $folder -ChildPath 'governanceRelationships.json'
        [System.IO.File]::WriteAllText($path, ($configuration | ConvertTo-Json -Depth 5), [System.Text.UTF8Encoding]::new($false))

        return $path
    }

    # Ein Plan, wie Get-MemberPlan ihn liefert.
    function New-TestPlan {
        param(
            [string] $Fqdn = 'member1.example.com',

            [string] $TenantId = $script:MemberId,

            [string] $Mode = 'onboarding',

            [string] $PlanError = ''
        )

        return [pscustomobject]@{
            MemberFqdn         = $Fqdn
            MemberTenantId     = $TenantId
            Mode               = $Mode
            MasterTenantName   = $null
            ActiveCount        = 0
            ManagedCount       = 0
            Error              = if ($PlanError) { $PlanError } else { $null }
            Group              = $null
            Prefix             = $null
            Templates          = @()
            KnownTemplates     = @()
            TemplatesLoaded    = $false
            NoTemplatesMessage = ''
        }
    }

    function Test-WorldAuthorized {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [Parameter(Mandatory)]
            [object] $Tenant
        )

        $entry = $World.Engine.Tokens[$Tenant.Id]

        if ($null -eq $entry) {
            return $false
        }

        $claims = ConvertFrom-AccessToken -AccessToken $entry.Token

        return (@($claims.Wids | Where-Object { $_ -in @($global:HandshakeTest.TgaId, $global:HandshakeTest.GaId) }).Count -gt 0)
    }

    # Beenden einer Beziehung: nur 'Tenant Governance Relationship Administrator' oder 'Global Administrator' im gehaltenen
    # Token genügen; 'Tenant Governance Administrator' allein nicht.
    function Test-WorldTerminationAuthorized {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [Parameter(Mandatory)]
            [object] $Tenant
        )

        $entry = $World.Engine.Tokens[$Tenant.Id]

        if ($null -eq $entry) {
            return $false
        }

        $claims = ConvertFrom-AccessToken -AccessToken $entry.Token

        return (@($claims.Wids | Where-Object { $_ -in @($global:HandshakeTest.RaId, $global:HandshakeTest.GaId) }).Count -gt 0)
    }

    function New-WorldError {
        param(
            [Parameter(Mandatory)]
            [int] $StatusCode,

            [string] $Code = 'Error',

            [string] $Message = ''
        )

        return New-TestResult -StatusCode $StatusCode -Body ([pscustomobject]@{ error = [pscustomobject]@{ code = $Code; message = $Message } })
    }

    function Get-WorldResponse {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [string] $Method,

            [string] $Url,

            [string] $TenantId,

            [object] $Body
        )

        $tenant = $World.Tenants | Where-Object { $_.Id -eq $TenantId } | Select-Object -First 1

        if ($null -eq $tenant) {
            return New-TestResult -StatusCode 404
        }

        $api = if ($Url -match '^https://graph\.microsoft\.com/beta') { 'beta' } else { 'v1.0' }
        $path = ($Url -replace '^https://graph\.microsoft\.com/(v1\.0|beta)', '') -replace '\?.*$', ''
        $World.Calls.Add([pscustomobject]@{ Method = $Method; Url = $Url; Path = $path; TenantId = $TenantId; Kind = $tenant.Kind; Body = $Body; Api = $api })
        $World.Events.Add(('{0} {1} {2}' -f $Method, $tenant.Kind, $path))

        foreach ($rule in $tenant.Failures) {
            if ($rule.Remaining -eq 0 -or $Url -notmatch $rule.Pattern -or ($rule.Method -and $rule.Method -ne $Method)) {
                continue
            }

            if ($rule.Skip -gt 0) {
                $rule.Skip--
                continue
            }

            if ($rule.Remaining -gt 0) {
                $rule.Remaining--
            }

            if ($rule.Status -eq 0) {
                return New-TestResult -StatusCode 0 -ErrorText "Circuit breaker is open for [$TenantId] / Graph."
            }

            $failureMessage = if ($rule.Message) { $rule.Message } else { "Injected status $($rule.Status)" }
            $failure = [pscustomobject]@{ error = [pscustomobject]@{ code = 'InjectedFailure'; message = $failureMessage } }

            return New-TestResult -StatusCode $rule.Status -Body $failure
        }

        $isPimCall = ($Url -match '/v1\.0/me\?') -or
            ($Url -match 'roleAssignmentScheduleInstances|roleEligibilityScheduleInstances') -or
            ($Url -match 'roleAssignmentScheduleRequests' -and $Method -eq 'POST')

        if ($tenant.Delegated -and $isPimCall) {
            return New-WorldError -StatusCode 400 -Code 'Request_BadRequest' -Message $global:HandshakeTest.NoUserObjectMessage
        }

        if ($Url -match '/v1\.0/me\?') {
            return New-TestResult -Body ([pscustomobject]@{ id = $global:HandshakeTest.PrincipalId; userPrincipalName = $tenant.Account })
        }

        if ($Url -match 'roleAssignmentScheduleInstances') {
            return New-TestResult -Body ([pscustomobject]@{ value = @($tenant.Active) })
        }

        if ($Url -match 'roleEligibilityScheduleInstances') {
            return New-TestResult -Body ([pscustomobject]@{ value = @($tenant.Eligible) })
        }

        if ($Url -match 'roleAssignmentScheduleRequests' -and $Method -eq 'POST') {
            $request = $Body | ConvertFrom-Json

            if ($request.action -eq 'selfDeactivate') {
                foreach ($instance in @($tenant.Active | Where-Object { $_.roleDefinitionId -eq $request.roleDefinitionId })) {
                    $null = $tenant.Active.Remove($instance)
                }

                return New-TestResult -StatusCode 201 -Body ([pscustomobject]@{ id = 'request-8'; status = 'Revoked' })
            }

            if ($tenant.PendingApproval) {
                return New-TestResult -StatusCode 201 -Body ([pscustomobject]@{ id = 'request-9'; status = 'PendingApproval' })
            }

            $requested = $null

            if ($null -ne $request.PSObject.Properties['scheduleInfo'] -and $null -ne $request.scheduleInfo) {
                $requested = [System.Xml.XmlConvert]::ToTimeSpan($request.scheduleInfo.expiration.duration)
            }

            if ($null -eq $requested -and $tenant.DurationRefusal) {
                return New-WorldError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message $tenant.DurationRefusal
            }

            if ($null -ne $requested -and $tenant.MaximumActivationMinutes -gt 0 -and $requested.TotalMinutes -gt $tenant.MaximumActivationMinutes) {
                return New-WorldError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'The following policy rules failed: ["ExpirationRule"]'
            }

            $duration = if ($null -ne $requested) { $requested } else { [TimeSpan]::FromMinutes($tenant.ActivationDefaultMinutes) }
            $roleName = switch ($request.roleDefinitionId) {
                $global:HandshakeTest.TgaId { $global:HandshakeTest.TgaName }
                $global:HandshakeTest.RaId { $global:HandshakeTest.RaName }
                default { $global:HandshakeTest.GaName }
            }
            $activated = New-TestInstance -RoleName $roleName -RoleId $request.roleDefinitionId -Start ([datetime]::UtcNow) -End ([datetime]::UtcNow + $duration)
            $tenant.Active.Add($activated)

            return New-TestResult -StatusCode 201 -Body ([pscustomobject]@{ id = 'request-1'; status = 'Provisioned' })
        }

        if ($Url -notmatch '/tenantGovernance/') {
            return New-TestResult -StatusCode 404
        }

        if (-not (Test-WorldAuthorized -World $World -Tenant $tenant)) {
            $denied = [pscustomobject]@{ error = [pscustomobject]@{ code = 'Authorization_RequestDenied'; message = 'Insufficient privileges' } }

            return New-TestResult -StatusCode 403 -Body $denied
        }

        $governed = if ([uri]::UnescapeDataString($Url) -match "governedTenantId eq '([^']+)'") { $Matches[1] } else { '' }

        if ($Url -match '/tenantGovernance/settings') {
            return New-TestResult -Body ([pscustomobject]@{ canReceiveInvitations = $tenant.CanReceiveInvitations })
        }

        # Beenden einer Beziehung: PATCH im Member, status = terminated. Nur 'Tenant Governance Relationship Administrator' oder
        # 'Global Administrator' im gehaltenen Token genügen. Der Master zeigt den neuen Status nach TerminationLagReads Leseabfragen.
        if ($Url -match '/tenantGovernance/governanceRelationships/([^/?]+)$' -and $Method -eq 'PATCH') {
            $relationshipId = $Matches[1]

            if ($tenant.Kind -ne 'Member') {
                return New-WorldError -StatusCode 403 -Code 'Authorization_RequestDenied' -Message 'Only the governed tenant can terminate a relationship.'
            }

            if (-not (Test-WorldTerminationAuthorized -World $World -Tenant $tenant)) {
                return New-WorldError -StatusCode 403 -Code 'Authorization_RequestDenied' -Message 'The role Tenant Governance Relationship Administrator is required.'
            }

            $found = $null
            $owner = $null

            foreach ($candidateMaster in @($World.Tenants | Where-Object { $_.Kind -eq 'Master' })) {
                $pool = @($candidateMaster.Relationships) + @($candidateMaster.NewRelationships | ForEach-Object { $_.Item })
                $hit = $pool | Where-Object { $_.id -eq $relationshipId -and $_.governedTenantId -eq $tenant.Id } | Select-Object -First 1

                if ($null -ne $hit) {
                    $found = $hit
                    $owner = $candidateMaster
                    break
                }
            }

            if ($null -eq $found) {
                return New-WorldError -StatusCode 404 -Code 'ResourceNotFound' -Message 'The relationship was not found.'
            }

            $patch = $Body | ConvertFrom-Json

            if ($patch.status -ne 'terminated' -or $found.status -ne 'active') {
                return New-WorldError -StatusCode 400 -Code 'BadRequest' -Message 'Only an active relationship can be terminated.'
            }

            if ([int] $tenant.TerminationLagReads -gt 0) {
                $owner.PendingTerminations.Add([pscustomobject]@{ Item = $found; ReadsLeft = [int] $tenant.TerminationLagReads })
            }
            else {
                $found.status = 'terminated'
            }

            return New-TestResult -Body $found
        }

        if ($Url -match '/tenantGovernance/governanceRelationships') {
            foreach ($pending in @($tenant.PendingTerminations)) {
                if ($pending.ReadsLeft -gt 0) {
                    $pending.ReadsLeft--
                }
                else {
                    $pending.Item.status = 'terminated'
                }
            }

            $items = [System.Collections.Generic.List[object]]::new()

            foreach ($relationship in @($tenant.Relationships | Where-Object { $_.governedTenantId -eq $governed })) {
                $items.Add($relationship)
            }

            foreach ($entry in $tenant.NewRelationships) {
                if ($entry.Item.governedTenantId -ne $governed) {
                    continue
                }

                if ($entry.ReadsLeft -gt 0) {
                    $entry.ReadsLeft--
                    continue
                }

                $items.Add($entry.Item)
            }

            return New-TestResult -Body ([pscustomobject]@{ value = $items.ToArray() })
        }

        if ($Url -match '/tenantGovernance/governanceRequests') {
            if ($Method -eq 'GET') {
                $visible = [System.Collections.Generic.List[object]]::new()

                foreach ($entry in $World.Requests) {
                    $ownRequest = if ($tenant.Kind -eq 'Master') { $entry.MasterId -eq $tenant.Id } else { $entry.MemberId -eq $tenant.Id }

                    if (-not $ownRequest -or $entry.Payload.governedTenantId -ne $governed) {
                        continue
                    }

                    if ($tenant.Kind -eq 'Member' -and $entry.MemberReadsLeft -gt 0) {
                        $entry.MemberReadsLeft--
                        continue
                    }

                    $visible.Add($entry.Payload)
                }

                return New-TestResult -Body ([pscustomobject]@{ value = $visible.ToArray() })
            }

            if ($Method -eq 'POST') {
                if ($tenant.Kind -ne 'Master') {
                    return New-WorldError -StatusCode 403 -Code 'Authorization_RequestDenied' -Message 'Only the governing tenant can create requests.'
                }

                $created = $Body | ConvertFrom-Json
                $bindKey = if ($api -eq 'beta') { 'governancePolicyTemplate@odata.bind' } else { 'tenantGovernancePolicyTemplate@odata.bind' }
                $bind = $created.PSObject.Properties[$bindKey]

                if (($tenant.RequestsRejectV1 -and $api -eq 'v1.0') -or $null -eq $bind -or -not $created.governedTenantId) {
                    return New-WorldError -StatusCode 400 -Code 'BadRequest' -Message 'The governancePolicyTemplateOdata field is required.'
                }

                $prefix = "https://graph.microsoft.com/$api/directory/tenantGovernance/governancePolicyTemplates/"

                if (-not ([string] $bind.Value).StartsWith($prefix)) {
                    return New-WorldError -StatusCode 400 -Code 'BadRequest' -Message 'The template reference is not valid.'
                }

                $templateId = ([string] $bind.Value).Substring($prefix.Length)
                $template = $tenant.PolicyTemplates | Where-Object { $_.id -eq $templateId } | Select-Object -First 1

                if ($null -eq $template) {
                    return New-WorldError -StatusCode 404 -Code 'ResourceNotFound' -Message 'The policy template was not found.'
                }

                if ($tenant.RefuseWhenRelationshipExists) {
                    $known = [System.Collections.Generic.List[object]]::new()

                    foreach ($relationship in $tenant.Relationships) {
                        $known.Add($relationship)
                    }

                    foreach ($entry in $tenant.NewRelationships) {
                        $known.Add($entry.Item)
                    }

                    $active = @($known | Where-Object {
                            $_.governedTenantId -eq $created.governedTenantId -and $_.status -eq 'active' -and $_.policySnapshot.policyId -eq $templateId
                        })

                    if ($active.Count -gt 0) {
                        return New-WorldError -StatusCode 409 -Code 'Conflict' -Message 'A governance relationship for this policy template already exists.'
                    }
                }

                $member = $World.Tenants | Where-Object { $_.Id -eq $created.governedTenantId } | Select-Object -First 1
                $payload = [pscustomobject]@{
                    id                  = 'req-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
                    governingTenantId   = $tenant.Id
                    governedTenantId    = $created.governedTenantId
                    governingTenantName = 'Master GmbH'
                    governedTenantName  = if ($null -ne $member) { $member.Fqdn } else { '' }
                    status              = 'pending'
                    requestDateTime     = [datetime]::UtcNow.ToString('o')
                    expirationDateTime  = [datetime]::UtcNow.AddDays(7).ToString('o')
                    policySnapshot      = [pscustomobject]@{
                        policyId                               = $templateId
                        version                                = [int] $template.version
                        governedTenantCanTerminate             = $true
                        delegatedAdministrationRoleAssignments = @($template.delegatedAdministrationRoleAssignments)
                        multiTenantApplicationsToProvision     = @($template.multiTenantApplicationsToProvision)
                    }
                }
                $readsLeft = if ($null -ne $member) { [int] $member.RequestVisibilityReads } else { 0 }
                $World.Requests.Add([pscustomobject]@{ Payload = $payload; MasterId = $tenant.Id; MemberId = $created.governedTenantId; MemberReadsLeft = $readsLeft })

                return New-TestResult -StatusCode 201 -Body $payload
            }

            if ($Method -eq 'PATCH') {
                if ($tenant.Kind -ne 'Member') {
                    return New-WorldError -StatusCode 403 -Code 'Authorization_RequestDenied' -Message 'Only the governed tenant can accept a request.'
                }

                $requestId = ($Url -replace '\?.*$', '') -replace '^.*/', ''
                $entry = $World.Requests | Where-Object { $_.Payload.id -eq $requestId -and $_.MemberId -eq $tenant.Id } | Select-Object -First 1
                $patch = $Body | ConvertFrom-Json

                if ($null -eq $entry) {
                    return New-WorldError -StatusCode 404 -Code 'ResourceNotFound' -Message 'The request was not found.'
                }

                if ($patch.status -ne 'accepted' -or $entry.Payload.status -ne 'pending') {
                    return New-WorldError -StatusCode 400 -Code 'BadRequest' -Message 'Only a pending request can be accepted.'
                }

                $entry.Payload.status = 'accepted'
                $master = $World.Tenants | Where-Object { $_.Id -eq $entry.MasterId } | Select-Object -First 1
                $relationship = [pscustomobject]@{
                    id                  = [guid]::NewGuid().ToString()
                    governedTenantId    = $entry.MemberId
                    governingTenantId   = $entry.MasterId
                    governingTenantName = 'Master GmbH'
                    status              = 'active'
                    createdType         = 'approvedByAdmin'
                    policySnapshot      = $entry.Payload.policySnapshot
                }
                $master.NewRelationships.Add([pscustomobject]@{ Item = $relationship; ReadsLeft = [int] $master.RelationshipPropagationReads })

                return New-TestResult -Body $entry.Payload
            }
        }

        if ($Url -match '/tenantGovernance/governanceInvitations' -and $Method -eq 'GET') {
            $visible = [System.Collections.Generic.List[object]]::new()

            foreach ($invitation in $tenant.Invitations) {
                if ($invitation.governedTenantId -ne $governed) {
                    continue
                }

                if ($invitation.ReadsLeft -gt 0) {
                    $invitation.ReadsLeft--
                    continue
                }

                $visible.Add($invitation.Payload)
            }

            return New-TestResult -Body ([pscustomobject]@{ value = $visible.ToArray() })
        }

        if ($Url -match '/tenantGovernance/governanceInvitations$' -and $Method -eq 'POST') {
            $request = $Body | ConvertFrom-Json
            $payload = [pscustomobject]@{
                id                  = 'inv-' + [guid]::NewGuid().ToString('N').Substring(0, 8)
                governingTenantId   = $request.governingTenantId
                governedTenantId    = $tenant.Id
                governingTenantName = 'Master GmbH'
                governedTenantName  = $tenant.Fqdn
                createdDateTime     = [datetime]::UtcNow.ToString('o')
                expirationDateTime  = [datetime]::UtcNow.AddDays(7).ToString('o')
            }
            $tenant.Invitations.Add([pscustomobject]@{ Payload = $payload; governedTenantId = $tenant.Id; ReadsLeft = 0 })
            $master = $World.Tenants | Where-Object { $_.Id -eq $request.governingTenantId } | Select-Object -First 1

            if ($null -ne $master) {
                $master.Invitations.Add([pscustomobject]@{ Payload = $payload; governedTenantId = $tenant.Id; ReadsLeft = $master.PropagationReads })
            }

            return New-TestResult -StatusCode 201 -Body $payload
        }

        if ($Url -match '/tenantGovernance/governancePolicyTemplates' -and $Method -eq 'GET') {
            $all = @($tenant.PolicyTemplates)
            $pageSize = [int] $tenant.PolicyTemplatePageSize

            if ($pageSize -le 0 -or $all.Count -le $pageSize) {
                return New-TestResult -Body ([pscustomobject]@{ value = $all })
            }

            $skip = if ($Url -match '[?&]\$skiptoken=(\d+)') { [int] $Matches[1] } else { 0 }
            $page = [ordered]@{ value = @($all | Select-Object -Skip $skip -First $pageSize) }

            if ($skip + $pageSize -lt $all.Count) {
                $page['@odata.nextLink'] = 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates?$skiptoken=' + ($skip + $pageSize)
            }

            return New-TestResult -Body ([pscustomobject] $page)
        }

        return New-TestResult -StatusCode 404
    }

    function Get-WorldCall {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [string] $Method = '',

            [string] $Kind = '',

            [string] $Path = ''
        )

        return @(
            $World.Calls | Where-Object {
                (-not $Method -or $_.Method -eq $Method) -and
                (-not $Kind -or $_.Kind -eq $Kind) -and
                (-not $Path -or $_.Path -like $Path)
            }
        )
    }

    function Find-WorldEvent {
        param(
            [Parameter(Mandatory)]
            [object] $World,

            [Parameter(Mandatory)]
            [string] $Like
        )

        return @(
            for ($index = 0; $index -lt $World.Events.Count; $index++) {
                if ($World.Events[$index] -like $Like) {
                    $index
                }
            }
        )
    }

    function Set-TestRoles {
        param(
            [Parameter(Mandatory)]
            [object] $Tenant,

            [string[]] $Active = @(),

            [string[]] $Eligible = @()
        )

        $Tenant.Active.Clear()
        $Tenant.Eligible.Clear()

        foreach ($instance in @(New-TestRoleInstances -Role $Active)) {
            $Tenant.Active.Add($instance)
        }

        foreach ($instance in @(New-TestRoleInstances -Role $Eligible)) {
            $Tenant.Eligible.Add($instance)
        }
    }

    # -RenewExpiringRole ist im Kontext der Erneuerung eingeschaltet ($script:BatchAutoRenew); -NoRenew schaltet es für einen Aufruf aus.
    $script:BatchAutoRenew = $false

    function Invoke-TestBatch {
        param(
            [Parameter(Mandatory)]
            [string[]] $Member,

            [switch] $PlanOnly,

            [switch] $NoRenew,

            [hashtable] $Option = @{}
        )

        $batchParameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = $Member
        }

        if ($script:BatchAutoRenew -and -not $NoRenew) {
            $batchParameters.RenewExpiringRole = $true
        }

        foreach ($key in $Option.Keys) {
            $batchParameters[$key] = $Option[$key]
        }

        return @(Invoke-HandshakeBatch @batchParameters -WhatIf:$PlanOnly -Confirm:$false)
    }

    # Baut aus den Ausgaben eines Laufs (*>&1) die Zeilen der Konsole. Jeder Write-Host-Aufruf ist ein InformationRecord;
    # Teilstücke mit NoNewLine gehören zur selben Zeile wie das folgende.
    function Get-ConsoleLineText {
        param(
            [AllowNull()]
            [AllowEmptyCollection()]
            [object[]] $Output
        )

        $lines = [System.Collections.Generic.List[string]]::new()
        $current = [System.Text.StringBuilder]::new()
        $open = $false

        foreach ($item in @($Output)) {
            if ($item -isnot [System.Management.Automation.InformationRecord]) {
                continue
            }

            $data = $item.MessageData
            $isHostMessage = $data -is [System.Management.Automation.HostInformationMessage]
            $text = if ($isHostMessage) { [string] $data.Message } else { [string] $data }
            [void] $current.Append($text)
            $open = $true

            if (-not ($isHostMessage -and $data.NoNewLine)) {
                $lines.Add($current.ToString())
                [void] $current.Clear()
                $open = $false
            }
        }

        if ($open) {
            $lines.Add($current.ToString())
        }

        return $lines.ToArray()
    }
}

AfterAll {
    foreach ($name in $script:EngineStubNames) {
        Remove-Item -Path "function:global:$name" -ErrorAction SilentlyContinue
    }

    foreach ($folder in $script:ConfigFolders) {
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
    }

    Remove-Variable -Name HandshakeTest -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Script structure' {
    BeforeAll {
        $toolkitDir = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
        $moduleFiles = @(
            'Diagnostics.ps1', 'Console.ps1', 'Engine.ps1', 'Authentication.ps1',
            'Pim.ps1', 'Templates.ps1', 'Relationships.ps1', 'Termination.ps1'
        ) | ForEach-Object { Join-Path -Path $toolkitDir -ChildPath $_ }

        $allParseErrors = [System.Collections.Generic.List[object]]::new()
        foreach ($fileToCheck in (@($script:HandshakePath) + $moduleFiles)) {
            $fileTokens = $null
            $fileErrors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($fileToCheck, [ref] $fileTokens, [ref] $fileErrors)
            foreach ($err in @($fileErrors)) {
                $allParseErrors.Add($err)
            }
        }

        $entryText = [System.IO.File]::ReadAllText($script:HandshakePath)
        $moduleText = @(
            foreach ($moduleFile in $moduleFiles) {
                ([System.IO.File]::ReadAllText($moduleFile) -replace '(?m)^#Requires\s+-Version\s+7\.6\r?\n?', '')
            }
        ) -join [Environment]::NewLine

        $combinedText = $entryText + [Environment]::NewLine + $moduleText
        $tokens = $null
        $combinedErrors = $null
        $script:Ast = [System.Management.Automation.Language.Parser]::ParseInput($combinedText, [ref] $tokens, [ref] $combinedErrors)
        foreach ($err in @($combinedErrors)) {
            $allParseErrors.Add($err)
        }

        $script:Tokens = $tokens
        $script:ParseErrors = $allParseErrors.ToArray()
        $script:ScriptText = $combinedText
        $script:EntryScriptText = $entryText
        $script:DefinedFunctions = @(
            $script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
                ForEach-Object { $_.Name }
        )
    }

    It 'parses without errors' {
        $script:ParseErrors.Count | Should -Be 0
    }

    It 'creates engine-owned classes from the cmdlet parameter type, never from an AzureApiEngine type literal' {
        $script:ScriptText | Should -Not -Match '\[AzureApiEngine\.'
        $script:ScriptText | Should -Not -Match '(?i)New-Object\s+AzureApiEngine\.'
        $script:ScriptText | Should -Match "Parameters\['RetryPolicyConfig'\]"
        $script:ScriptText | Should -Match 'Activator.*CreateInstance'
        $script:ScriptText | Should -Match 'Assert-GovernanceTypeIdentity'
    }

    It 'offers exactly the agreed parameters and no role parameter' {
        $common = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
        $actual = @((Get-Command -Name $script:HandshakePath).Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object)
        $expected = @(
            'ConfigurationPath', 'Diagnostic', 'EngineModulePath', 'GovernedTenantFqdn', 'GoverningTenantFqdn', 'LogPath',
            'RenewExpiringRole', 'RoleActivationDurationMinutes', 'RoleActivationJustification',
            'RoleActivationTicketNumber', 'RoleActivationTicketSystem', 'TimeoutMinutes'
        ) | Sort-Object

        $actual | Should -Be $expected
        (Get-Command -Name $script:HandshakePath).Parameters.ContainsKey('WhatIf') | Should -BeTrue
    }

    It 'offers -RenewExpiringRole as a switch that is off by default and hands it down to the role preparation' {
        $targets = @(
            , @($null, 'RenewExpiringRole')
            , @('Invoke-HandshakeBatch', 'RenewExpiringRole')
            , @('Initialize-MasterPhase', 'RenewExpiringRole')
            , @('Invoke-MemberWorkflow', 'RenewExpiringRole')
            , @('Invoke-MemberPhase1', 'RenewExpiringRole')
            , @('Initialize-GovernanceRole', 'RenewExpiringRole')
        )

        foreach ($target in $targets) {
            $command = if ($null -eq $target[0]) { Get-Command -Name $script:HandshakePath } else { Get-Command -Name $target[0] }
            $parameters = if ($null -eq $target[0]) {
                $script:Ast.ParamBlock.Parameters
            }
            else {
                $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $target[0] }, $true)
                $function.Body.ParamBlock.Parameters
            }
            $parameter = $parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $target[1] }

            "$($target[0]) $($command.Parameters[$target[1]].ParameterType.Name)" | Should -Be "$($target[0]) SwitchParameter"
            "$($target[0]) has a default value: $($null -ne $parameter.DefaultValue)" | Should -Be "$($target[0]) has a default value: False"
        }

        # Jede Stufe gibt den Schalter weiter, damit er bis vor selfDeactivate wirkt.
        foreach ($name in 'Invoke-HandshakeBatch', 'Initialize-MasterPhase', 'Invoke-MemberWorkflow', 'Invoke-MemberPhase1') {
            $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            $function.Body.Extent.Text | Should -Match 'RenewExpiringRole\s*=\s*\[bool\] \$RenewExpiringRole'
        }

        $script:ScriptText | Should -Match '(?s)\$batchParameters = @\{[^}]*RenewExpiringRole\s*=\s*\[bool\] \$RenewExpiringRole'
    }

    It 'never reads the PIM policy: no policy endpoint, no policy scope, no policy parsing' {
        $script:ScriptText | Should -Not -Match '(?i)roleManagementPolic|policies/|RolePolicyAssignments'
        $script:ScriptText | Should -Not -Match 'RoleManagementPolicy\.Read'
        $script:ScriptText | Should -Not -Match 'maximumDuration|Expiration_EndUser|Approval_EndUser|isApprovalRequired|enabledRules'
        $script:DefinedFunctions | Should -Not -Contain 'Get-RoleActivationMaximum'
        $script:DefinedFunctions | Should -Not -Contain 'Assert-RenewalAllowedByPolicy'
        $script:DefinedFunctions | Should -Not -Contain 'ConvertFrom-IsoDuration'
    }

    It 'calls Invoke-AzureApiRequest only inside the engine-backed Invoke-MgGraphRequest adapter' {
        $calls = @(
            $script:Ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-AzureApiRequest'
                }, $true)
        )
        $calls.Count | Should -Be 1

        $parent = $calls[0].Parent

        while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
            $parent = $parent.Parent
        }

        $parent.Name | Should -Be 'Invoke-MgGraphRequest'
    }

    It 'writes to the console only in Write-Log, writes no escape sequence by hand and keeps the output filter for tokens in front of every console write' {
        $outputCalls = @(
            $script:Ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @('Write-Host', 'Write-Warning', 'Write-Output', 'Write-Information', 'Out-Host')
                }, $true)
        )
        $outputCalls.Count | Should -BeGreaterThan 0

        foreach ($call in $outputCalls) {
            $parent = $call.Parent

            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $parent = $parent.Parent
            }

            $parent.Name | Should -Be 'Write-Log'
        }

        $script:ScriptText | Should -Not -Match '\[Console\]::(Write|WriteLine|Out|SetOut)\b|\$Host\.UI\.(Write|RawUI\.Foreground|RawUI\.Background)|\$PSStyle'
        $script:ScriptText | Should -Not -Match '(?i)\[char\]\s*(27|0x1b)\b|\\e\[|\\x1b|\\u001b|\$\(\[char\]27\)'

        $writeLog = $script:Ast.Find({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $node.Name -eq 'Write-Log' }, $true)
        $writeLog.Extent.Text | Should -Match 'Protect-SensitiveText -Value \$Message'
        $writeLog.Extent.Text | Should -Match 'Object\s*=\s*\(Protect-SensitiveText -Value \$segment\.Text\)'
    }

    It 'writes the status symbols and the frame characters as code points, not as literals, so that every editor keeps the file as it is' {
        $literals = @($script:Tokens | Where-Object { $_.Kind -ne 'Comment' -and $_.Text -match '[\u2190-\u21FF\u2500-\u257F\u25A0-\u25FF\u2700-\u27BF]' })

        $literals | Should -BeNullOrEmpty
    }

    It 'offers -Diagnostic as a switch that only shows the detail lines on the console, and reads it in Write-Log alone' {
        $parameter = $script:Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Diagnostic' }
        $parameter | Should -Not -BeNullOrEmpty
        $parameter.StaticType.Name | Should -Be 'SwitchParameter'

        $uses = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -eq 'Diagnostic' }, $true))
        $uses.Count | Should -Be 2
        $script:ScriptText | Should -Match '\$script:DiagnosticOutput = \[bool\] \$Diagnostic'

        $readers = @($script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -eq 'script:DiagnosticOutput' }, $true))

        foreach ($reader in $readers) {
            $parent = $reader.Parent

            while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $parent = $parent.Parent
            }

            # Außerhalb einer Funktion steht nur die Zuweisung der Hauptlogik, die den Wert aus dem Schalter setzt.
            if ($null -ne $parent) {
                $parent.Name | Should -Be 'Write-Log'
            }
        }
    }

    It 'documents the console output, -Diagnostic, the ASCII fallback, the summary and the plain log file in the help' {
        $help = [regex]::Match($script:ScriptText, '(?s)^.*?#>').Value

        $help | Should -Match '\.PARAMETER Diagnostic'
        $help | Should -Match 'Konsolenausgabe:\s+Reine\s+Darstellung'
        $help | Should -Match 'VORBEREITUNG,\s+PHASE\s+1\s+·\s+MASTER,\s+PHASE\s+2\s+·\s+TEMPLATES'
        $help | Should -Match 'ABGLEICH,\s+REQUESTS,\s+ANNAHME,\s+PRÜFUNG\s+und\s+BEENDEN'
        $help | Should -Match 'Master\s+0,\s+Member\s+1,\s+je\s+Template\s+2'
        $help | Should -Match '\(\[OK\]\s+\[FEHLER\]\s+\[WARN\]\s+\[INFO\]\s+\[>\]\s+\[\?\]\)'
        $help | Should -Match 'NO_COLOR'
        $help | Should -Match 'Anmeldungen:\s+N\s+\(Master\s+a,\s+Member\s+b\)'
        $help | Should -Match 'Klartext\s+\(UTF-8\)\s+ohne\s+Farb-,\s+Rahmen-\s+und\s+Symbolzeichen'
        $help | Should -Match 'Request\s+über\s+beta\s+angelegt'
        $help | Should -Match 'Ändert\s+weder\s+den\s+Ablauf\s+noch\s+die\s+Logdatei\s+noch\s+die\s+Ergebnisse'
    }

    It 'contains no backtick, Graph SDK, device code, second terminal or unwanted transport and uses LoginHint only tenant-locally' {
        $backtick = [string] [char] 96
        $script:ScriptText | Should -Not -Match ([regex]::Escape($backtick))
        $script:ScriptText | Should -Not -Match 'Connect-MgGraph|Disconnect-MgGraph|Get-MgContext|Set-MgGraphOption|Microsoft\.Graph'
        $script:DefinedFunctions | Should -Contain 'Invoke-MgGraphRequest'
        $script:ScriptText | Should -Not -Match 'UseDeviceCode|\bWAM\b'
        $script:ScriptText | Should -Match '\$connectParameters\.LoginHint\s*=\s*\[string\] \$Session\.LoginHint'
        $script:ScriptText | Should -Match 'only same|nur.*denselben Tenant|identischer Tenant-ID'
        $script:ScriptText | Should -Not -Match 'Start-Process|Start-Job|Start-ThreadJob|Runspace|master-context|member-status'
        $script:ScriptText | Should -Not -Match 'Wait-AzureApiResult|Add-AzureApiRequest|Invoke-RestMethod|Invoke-WebRequest'
    }

    It 'resolves every command reference to a defined function, a cmdlet or an engine cmdlet' {
        $unresolved = [System.Collections.Generic.List[string]]::new()

        foreach ($command in $script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $command.GetCommandName()

            if (-not $name -or $script:DefinedFunctions -contains $name -or $script:EngineStubNames -contains $name) {
                continue
            }

            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                $unresolved.Add($name)
            }
        }

        $unresolved | Should -BeNullOrEmpty
    }

    It 'requires PowerShell 7.6 in the first line and keeps no workaround for Windows PowerShell 5.1' {
        $firstLine = ($script:EntryScriptText -split '\r?\n')[0]

        $firstLine | Should -Be '#Requires -Version 7.6'
        $script:DefinedFunctions | Should -Not -Contain 'Assert-PowerShellVersion'
        $script:DefinedFunctions | Should -Not -Contain 'Get-DefaultEngineModulePath'
        $script:EntryScriptText | Should -Not -Match 'MinimumPowerShellVersion|PSVersionTable'
    }

    It 'resolves the default engine folder with $PSScriptRoot in the parameter default' {
        $parameter = $script:Ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'EngineModulePath' }

        $parameter.DefaultValue.Extent.Text | Should -Be '(Join-Path -Path $PSScriptRoot -ChildPath ''AzureApiEngine'')'
    }

    It 'has no function with a role name parameter and no fixed role IDs' {
        $roleNameParameters = @(
            $script:Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.ParameterAst] }, $true) |
                Where-Object { $_.Name.VariablePath.UserPath -eq 'RoleName' }
        )

        $roleNameParameters.Count | Should -Be 0
        $script:ScriptText | Should -Not -Match '1981f584|62e90394|b8e31d83|08372b87'
    }

    It 'contains no GUID literal but the client ID of the Microsoft Graph Command Line Tools: every role ID comes from a lookup of the Master session' {
        $guids = @([regex]::Matches($script:ScriptText, '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}') | ForEach-Object { $_.Value.ToLowerInvariant() } | Select-Object -Unique)

        $guids | Should -Be @('14d82eec-204b-4c2f-b7e8-296a70dab67e')
    }

    It 'decides on the delegation from the token before the first PIM call of the role preparation' {
        $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Initialize-GovernanceRole' }, $true)
        $commands = @($function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true))
        $names = @($commands | ForEach-Object { $_.GetCommandName() })

        $firstDelegation = $names.IndexOf('Initialize-DelegatedRole')
        $firstResolve = $names.IndexOf('Resolve-DelegatedRole')
        $firstPim = $names.IndexOf('Get-SignedInPrincipalId')

        $firstResolve | Should -BeGreaterOrEqual 0
        $firstResolve | Should -BeLessThan $firstDelegation
        $firstDelegation | Should -BeLessThan $firstPim
        $firstPim | Should -BeLessThan $names.IndexOf('Resolve-GovernanceRole')
    }

    It 'takes the role of a delegated account without a PIM call, an activation, a second sign-in or a write of its own' {
        $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Initialize-DelegatedRole' }, $true)
        $names = @($function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $forbidden = @(
            'Invoke-Graph', 'Get-GraphCollection', 'Get-SignedInPrincipalId', 'Get-GovernanceRoleInstance', 'Enable-GovernancePimRole',
            'Disable-GovernancePimRole', 'Invoke-GovernanceRoleRenewal', 'Update-GovernanceSessionToken', 'Request-EngineToken',
            'Connect-GovernanceTenant', 'Wait-GovernanceRoleActivation', 'Resolve-ActivationDuration'
        )

        @($names | Where-Object { $_ -in $forbidden }) | Should -BeNullOrEmpty
        $names | Should -Contain 'Test-GovernanceAccess'
        $names | Should -Contain 'Assert-SessionLifetime'
    }

    It 'accepts 1 to 1440 minutes for the role activation in the script and in every function that takes it, with no default value' {
        $targets = @(
            , @($script:HandshakePath, 'RoleActivationDurationMinutes')
            , @('Invoke-HandshakeBatch', 'RoleActivationDurationMinutes')
            , @('Initialize-MasterPhase', 'RoleActivationDurationMinutes')
            , @('Invoke-MemberWorkflow', 'RoleActivationDurationMinutes')
            , @('Invoke-MemberPhase1', 'RoleActivationDurationMinutes')
            , @('Initialize-GovernanceRole', 'DurationMinutes')
            , @('Enable-GovernancePimRole', 'DurationMinutes')
            , @('Invoke-GovernanceRoleRenewal', 'DurationMinutes')
        )

        foreach ($target in $targets) {
            $range = (Get-Command -Name $target[0]).Parameters[$target[1]].Attributes |
                Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }

            "$($target[0]) $($target[1]) $($range.MinRange)-$($range.MaxRange)" | Should -Be "$($target[0]) $($target[1]) 1-1440"
        }

        # Ohne Angabe des Operators hat die Dauer keinen Wert; die Stufen reichen sie nur weiter, wenn sie gesetzt ist.
        $optional = @(
            , @($null, 'RoleActivationDurationMinutes')
            , @('Invoke-HandshakeBatch', 'RoleActivationDurationMinutes')
            , @('Initialize-MasterPhase', 'RoleActivationDurationMinutes')
            , @('Invoke-MemberWorkflow', 'RoleActivationDurationMinutes')
            , @('Invoke-MemberPhase1', 'RoleActivationDurationMinutes')
            , @('Initialize-GovernanceRole', 'DurationMinutes')
            , @('Enable-GovernancePimRole', 'DurationMinutes')
            , @('Invoke-GovernanceRoleRenewal', 'DurationMinutes')
        )

        foreach ($target in $optional) {
            $parameters = if ($null -eq $target[0]) {
                $script:Ast.ParamBlock.Parameters
            }
            else {
                $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $target[0] }, $true)
                $function.Body.ParamBlock.Parameters
            }
            $parameter = $parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $target[1] }

            $parameter | Should -Not -BeNullOrEmpty
            "$($target[0]) $($target[1]) has a default value: $($null -ne $parameter.DefaultValue)" | Should -Be "$($target[0]) $($target[1]) has a default value: False"
        }

        $script:ScriptText | Should -Not -Match 'DefaultActivationDurationMinutes'
    }

    It 'refuses an activation duration of 0 or more than 1440 minutes when the script is called, but not 29' {
        { & $script:HandshakePath -GoverningTenantFqdn 'governing.example.com' -GovernedTenantFqdn 'member.example.com' -RoleActivationDurationMinutes 0 } |
            Should -Throw
        { & $script:HandshakePath -GoverningTenantFqdn 'governing.example.com' -GovernedTenantFqdn 'member.example.com' -RoleActivationDurationMinutes 1441 } |
            Should -Throw

        $range = (Get-Command -Name $script:HandshakePath).Parameters['RoleActivationDurationMinutes'].Attributes |
            Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }

        $range.MinRange | Should -BeLessThan 29
    }

    It 'gives the batch the same role and timeout options as the script' {
        $scriptCommand = Get-Command -Name $script:HandshakePath
        $batchCommand = Get-Command -Name Invoke-HandshakeBatch
        $rangeOf = {
            param($Command, $Name)

            $range = $Command.Parameters[$Name].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] }

            if ($range) { "$($range.MinRange)-$($range.MaxRange)" } else { 'none' }
        }

        foreach ($name in 'RoleActivationDurationMinutes', 'RoleActivationJustification', 'RoleActivationTicketNumber', 'RoleActivationTicketSystem', 'TimeoutMinutes') {
            $batchCommand.Parameters[$name].ParameterType | Should -Be $scriptCommand.Parameters[$name].ParameterType
            "$name $(& $rangeOf $batchCommand $name)" | Should -Be "$name $(& $rangeOf $scriptCommand $name)"
        }

        $batchCommand.Parameters.ContainsKey('WhatIf') | Should -BeTrue
    }

    It 'runs Phase 2 only from Invoke-MemberPhase1, which runs in the Member session, and leaves no extension marker behind' {
        $calls = @(
            $script:Ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-MemberPhase2'
                }, $true)
        )
        $calls.Count | Should -Be 1

        $parent = $calls[0].Parent

        while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
            $parent = $parent.Parent
        }

        $parent.Name | Should -Be 'Invoke-MemberPhase1'
        $script:ScriptText | Should -Not -Match 'PHASE-2-ERWEITERUNGSPUNKT'
    }

    It 'sends write requests from exactly six functions: the PIM activation and deactivation, the invitation, the request (v1.0 and beta), the acceptance and the termination of a relationship' {
        $writes = foreach ($node in $script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-Graph' }, $true)) {
            $elements = @($node.CommandElements)
            $method = ''

            for ($index = 0; $index -lt $elements.Count; $index++) {
                if ($elements[$index] -is [System.Management.Automation.Language.CommandParameterAst] -and $elements[$index].ParameterName -eq 'Method') {
                    $method = $elements[$index + 1].Extent.Text
                }
            }

            $owner = $node.Parent

            while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                $owner = $owner.Parent
            }

            # Ohne -Method (Splatting) liest nur Get-GraphCollection, und zwar mit GET.
            if ($method -notin @('GET', '')) {
                '{0} {1}' -f $owner.Name, $method
            }
            elseif ($method -eq '') {
                'splat {0}' -f $owner.Name
            }
        }

        @($writes | Sort-Object) | Should -Be @(
            'Approve-GovernanceRequest PATCH'
            'Disable-GovernancePimRole POST'
            'Enable-GovernancePimRole POST'
            'New-GovernanceInvitation POST'
            'New-GovernanceRequest POST'
            'New-GovernanceRequest POST'
            'splat Get-GraphCollection'
            'Stop-GovernanceRelationship PATCH'
        )
        $validate = (Get-Command -Name Invoke-Graph).Parameters['Method'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] }
        $validate.ValidValues | Should -Be @('GET', 'POST', 'PATCH')
        # Beenden gibt es nur als PATCH über Stop-GovernanceRelationship (v1.0, ohne beta und ohne DELETE).
        $script:ScriptText | Should -Not -Match '(?i)requestTermination|-Method\s+DELETE'
        $script:ScriptText | Should -Not -Match '(?i)beta.{0,40}governanceRelationships|governanceRelationships.{0,40}beta'
    }

    It 'runs Invoke-MemberPhase1 only inside Use-GovernanceSession with the Member session' {
        $calls = @(
            $script:Ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Invoke-MemberPhase1'
                }, $true)
        )
        $calls.Count | Should -Be 1

        $parent = $calls[0].Parent

        while ($null -ne $parent -and -not ($parent -is [System.Management.Automation.Language.CommandAst] -and $parent.GetCommandName() -eq 'Use-GovernanceSession')) {
            $parent = $parent.Parent
        }

        $parent | Should -Not -BeNullOrEmpty
        $parent.Extent.Text | Should -Match '-Session \$memberSession'
    }

    It 'documents DurationSeconds in the OUTPUTS help and the activation without a duration of its own, and the renewal switch, without the old fixed default' {
        $outputs = [regex]::Match($script:ScriptText, '(?s)\.OUTPUTS(.*?)\.NOTES').Groups[1].Value
        $help = [regex]::Match($script:ScriptText, '(?s)^.*?#>').Value

        $outputs | Should -Match 'Duration, DurationSeconds und Message'
        $help | Should -Match 'Bereich 1 bis 1440'
        $help | Should -Match 'sendet\s+selfActivate\s+keine\s+eigene\s+Dauer'
        $help | Should -Match 'Das\s+Tenant\s+verlangt\s+eine\s+Aktivierungsdauer;\s+-RoleActivationDurationMinutes\s+angeben'
        $help | Should -Match '\.PARAMETER RenewExpiringRole'
        $help | Should -Match 'Ohne\s+den\s+Schalter\s+deaktiviert\s+das\s+Skript\s+nie\s+eine\s+Rolle'
        $help | Should -Match 'Das\s+Skript\s+liest\s+die\s+PIM-Richtlinie\s+nie'
        $script:ScriptText | Should -Not -Match 'Bereich 30 bis 1440|Standard 60|Das Minimum von 30 Minuten'
        $script:ScriptText | Should -Not -Match 'Maximum laut Rolleneinstellung|Maximale Aktivierungsdauer nicht lesbar'
        $script:ScriptText | Should -Not -Match 'und wird verwendet'
    }

    It 'documents the sign-in of a Master account in a Member (delegation, GDAP) in the help, with the agreed texts' {
        $help = [regex]::Match($script:ScriptText, '(?s)^.*?#>').Value

        $help | Should -Match 'Anmeldung\s+mit\s+einem\s+Master-Konto\s+im\s+Member\s+\(Delegation,\s+GDAP\)'
        $help | Should -Match 'Das\s+Konto\s+ist\s+ein\s+delegierter\s+Administrator\s+ohne\s+Benutzerobjekt\s+und\s+hat\s+die\s+Rolle\s+nicht\s+im\s+Token\.\s+Gruppenmitgliedschaft\s+im\s+Master\s+und\s+die\s+Rolle\s+im\s+Template\s+prüfen\.'
        $help | Should -Match 'Rolle\s+über\s+Delegation\s+im\s+Token,\s+Restlaufzeit\s+N\s+Minuten\s+\(begrenzt\s+durch:\s+Token\)'
        $help | Should -Match '<Rolle>\s+\(Delegation\)'
        $help | Should -Match 'keine\s+zweite\s+Anmeldung'
    }

    It 'documents the termination of orphaned and empty relationships in the help, with the agreed texts and the requirement of the role' {
        $help = [regex]::Match($script:ScriptText, '(?s)^.*?#>').Value

        $help | Should -Match 'Beenden\s+verwaister\s+und\s+leerer\s+Beziehungen'
        $help | Should -Match 'erste\s+8\s+Zeichen\s+der\s+Beziehungs-ID'
        $help | Should -Match 'Discovery\s+meldet\s+Orphan\s+und\s+Empty\s+ohne\s+Frage'
        $help | Should -Match 'nach\s+fehlerfreier\s+Request-Erstellung,\s+Annahme\s+und\s+Prüfung'
        $help | Should -Match "'Tenant\s+Governance\s+Relationship\s+Administrator',\s+ersatzweise\s+'Global\s+Administrator'"
        $help | Should -Match "'Tenant\s+Governance\s+Administrator'\s+genügt\s+nicht"
        $help | Should -Match 'Schutz\s+vor\s+Selbstaussperrung'
        $help | Should -Match 'TenantGovernance-Relationship\.ReadWrite\.All\s+ist\s+im\s+Member\s+optional'
        $help | Should -Match '(?s)Terminated.*TerminationFailed.*TerminationSkipped'
        $help | Should -Match 'Ohne\s+ausdrückliches\s+Ja\s+wird\s+nie\s+etwas\s+beendet'
        $help | Should -Match 'keinen\s+Rückfall\s+auf\s+beta'
        $help | Should -Match 'aktive\s+Beziehungen\s+im\s+Master\s+erneut\s+und\s+klassifiziert\s+Orphan\s+und\s+Empty'
        $help | Should -Match 'scheitert\s+die\s+zweite\s+Anmeldung,\s+bleibt\s+das\s+gehaltene\s+Token'
        $help | Should -Not -Match 'das Skript terminiert nichts|nie terminiert|Terminierung gehört nicht'
    }

    It 'asks only in Read-TerminationAnswer from the late termination phase, after request verification' {
        $callsOf = {
            param($Name)

            @(
                $script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $Name }, $true) |
                    ForEach-Object {
                        $owner = $_.Parent

                        while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                            $owner = $owner.Parent
                        }

                        $owner.Name
                    }
            )
        }

        @(& $callsOf 'Read-TerminationAnswer') | Should -Be @('Invoke-TerminationPhase')
        @(& $callsOf 'Invoke-TerminationPhase') | Should -Be @('Invoke-MemberPhase2', 'Invoke-MemberPhase2')
        @($script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and $n.Member.Value -eq 'PromptForChoice' }, $true)).Count | Should -Be 0

        $phase2 = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MemberPhase2' }, $true)
        $terminationCalls = @($phase2.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-TerminationPhase' }, $true) | Sort-Object { $_.Extent.StartOffset })
        $terminationCalls.Count | Should -Be 2
        $verifyCalls = @($phase2.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Confirm-AcceptedRelationship' }, $true) | Sort-Object { $_.Extent.StartOffset })
        $terminationCalls[-1].Extent.StartOffset | Should -BeGreaterThan $verifyCalls[-1].Extent.StartOffset
    }

    It 'terminates only from Invoke-MemberPhase2, after the creation, acceptance and verification of the requests, and writes only through Stop-GovernanceRelationship' {
        $callsOf = {
            param($Name)

            @(
                $script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq $Name }, $true) |
                    ForEach-Object {
                        $owner = $_.Parent

                        while ($null -ne $owner -and $owner -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                            $owner = $owner.Parent
                        }

                        $owner.Name
                    }
            )
        }

        @(& $callsOf 'Stop-GovernanceRelationship') | Should -Be @('Invoke-RelationshipTermination')
        @(& $callsOf 'Invoke-RelationshipTermination') | Should -Be @('Invoke-TerminationPhase')

        $phase2 = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MemberPhase2' }, $true)
        $names = @($phase2.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })

        $names | Should -Contain 'Invoke-TerminationPhase'
        $termination = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-TerminationPhase' }, $true)
        $terminationNames = @($termination.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $terminationNames | Should -Contain 'Get-ReconciliationPlan'
        $terminationNames | Should -Contain 'Get-GovernanceRelationship'
        $terminationNames | Should -Contain 'Invoke-RelationshipTermination'

        $script:ScriptText | Should -Match "status\s*=\s*'terminated'"
        @([regex]::Matches($script:ScriptText, "status\s*=\s*'terminated'")).Count | Should -Be 1
    }

    It 'has no ShouldProcess in the termination: -Confirm:$false must never mean yes there, and nothing terminates without an explicit answer' {
        foreach ($name in 'Stop-GovernanceRelationship', 'Invoke-TerminationPhase', 'Invoke-RelationshipTermination', 'Get-TerminationPromptMode', 'Read-TerminationAnswer') {
            $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name }, $true)
            $methodCalls = @(
                $function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] }, $true) |
                    ForEach-Object { $_.Member.Extent.Text }
            )
            $paramBlock = $function.Body.ParamBlock
            $bindings = if ($null -ne $paramBlock) { @($paramBlock.Attributes | Where-Object { $_.TypeName.Name -eq 'CmdletBinding' }) } else { @() }
            $parameterNames = if ($null -ne $paramBlock) { @($paramBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath }) } else { @() }

            $methodCalls | Should -Not -Contain 'ShouldProcess'
            $methodCalls | Should -Not -Contain 'ShouldContinue'
            @($bindings | ForEach-Object { $_.NamedArguments.ArgumentName }) | Should -Not -Contain 'SupportsShouldProcess'
            $parameterNames | Should -Not -Contain 'Confirm'
        }
    }

    It 'takes the termination role of a delegated account without a PIM call, an activation, a second sign-in or a write of its own' {
        $function = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Initialize-DelegatedTerminationRole' }, $true)
        $names = @($function.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
        $forbidden = @(
            'Invoke-Graph', 'Get-GraphCollection', 'Get-SignedInPrincipalId', 'Get-GovernanceRoleInstance', 'Enable-GovernancePimRole',
            'Disable-GovernancePimRole', 'Invoke-GovernanceRoleRenewal', 'Update-GovernanceSessionToken', 'Request-EngineToken',
            'Connect-GovernanceTenant', 'Wait-GovernanceRoleActivation', 'Resolve-ActivationDuration', 'Test-GovernanceAccess'
        )

        @($names | Where-Object { $_ -in $forbidden }) | Should -BeNullOrEmpty
        $names | Should -Contain 'Resolve-DelegatedRole'
    }

    It 'reports a role activated in this run through Test-RoleActivatedInRun on the success path and on the failure path of a Member' {
        $workflow = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MemberWorkflow' }, $true)
        $calls = @(
            $workflow.Body.FindAll({
                    param($n)
                    $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Test-RoleActivatedInRun'
                }, $true)
        )

        $calls.Count | Should -Be 2
        # Keine zweite Berechnung am Ergebnis vorbei: RoleActivated kommt nur von dieser Funktion.
        $workflow.Body.Extent.Text | Should -Not -Match 'RoleActivated\s*=\s*(if|\[bool\])'
    }

    It 'resolves the termination role before questions in the Member phase, never in the Master phase or before Member sign-in' {
        $phase1 = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-MemberPhase1' }, $true)
        @($phase1.Body.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -match 'TerminationRole' }, $true)).Count | Should -Be 0

        $master = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Initialize-MasterPhase' }, $true)
        $master.Body.Extent.Text | Should -Not -Match 'TerminationRole'

        $terminationPhase = $script:Ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Invoke-TerminationPhase' }, $true)
        $terminationPhase.Body.Extent.Text | Should -Match 'Resolve-TerminationPrerequisite'
        $terminationPhase.Body.Extent.Text | Should -Match 'Read-TerminationAnswer'
    }

    It 'keeps the optional Member scope out of the required scopes' {
        $script:MemberRequiredScopes | Should -Not -Contain 'TenantGovernance-Relationship.ReadWrite.All'
        $script:MasterRequiredScopes | Should -Not -Contain 'TenantGovernance-Relationship.ReadWrite.All'
        $script:MemberOptionalScopes | Should -Be @('TenantGovernance-Relationship.ReadWrite.All')
        $script:TerminationRoleNames | Should -Be @('Tenant Governance Relationship Administrator', 'Global Administrator')
        $script:TerminationRoleNames | Should -Not -Contain 'Tenant Governance Administrator'
    }

    It 'stops more than 20 Members before any engine import or sign-in when the script runs' {
        $members = 1..21 | ForEach-Object { "member$_.example.com" }

        { & $script:HandshakePath -GoverningTenantFqdn 'governing.example.com' -GovernedTenantFqdn $members } |
            Should -Throw -ExpectedMessage '*21 Member*höchstens 20*mehrere Läufe*'
    }

    # Absichtlich bedingt übersprungen: Der Test lässt das Skript ohne Engine laufen und ist nur aussagekräftig, wenn neben
    # dem Skript kein Ordner AzureApiEngine liegt. Liegt er dort (Arbeitsplatz mit Engine), würde der Lauf die echte Engine
    # laden; den Ordner für den Test zu verschieben oder zu löschen, verbietet sich. Ohne den Ordner (etwa in einer
    # Pipeline) läuft der Test.
    It 'reports a missing engine module with the source, the required files and the default folder when the script runs' -Skip:(Test-Path -LiteralPath (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine')) {
        $failure = $null

        try {
            & $script:HandshakePath -GoverningTenantFqdn 'governing.example.com' -GovernedTenantFqdn 'member.example.com'
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'existiert nicht'
        $failure | Should -Match 'stellt Lennart bereit'
        $failure | Should -Match ([regex]::Escape((Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine')))
    }

    It 'reports a missing engine module with the hint where to get it when the script runs' {
        $emptyFolder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('engine-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $emptyFolder

        try {
            $failure = $null

            try {
                & $script:HandshakePath -GoverningTenantFqdn 'governing.example.com' -GovernedTenantFqdn 'member.example.com' -EngineModulePath $emptyFolder
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -Match "Die Datei 'AzureApiEngine.psd1' fehlt"
            $failure | Should -Match 'stellt Lennart bereit'
        }
        finally {
            Remove-Item -LiteralPath $emptyFolder -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'requests the agreed scopes for the Master and the Member and no policy scope' {
        $masterScopes = @(
            'RoleAssignmentSchedule.ReadWrite.Directory', 'RoleEligibilitySchedule.Read.Directory',
            'TenantGovernance-Invitation.Read.All', 'TenantGovernance-PolicyTemplate.Read.All', 'TenantGovernance-Relationship.Read.All',
            'TenantGovernance-Request.ReadWrite.All', 'TenantGovernance-Setting.Read.All', 'User.Read'
        )
        $memberScopes = @(
            'RoleAssignmentSchedule.ReadWrite.Directory', 'RoleEligibilitySchedule.Read.Directory',
            'TenantGovernance-Invitation.ReadWrite.All', 'TenantGovernance-Request.ReadWrite.All', 'User.Read'
        )

        $script:MasterRequiredScopes | Should -Contain 'TenantGovernance-PolicyTemplate.Read.All'
        @(Compare-Object -ReferenceObject $script:MasterRequiredScopes -DifferenceObject $masterScopes).Count | Should -Be 0
        @(Compare-Object -ReferenceObject $script:MemberRequiredScopes -DifferenceObject $memberScopes).Count | Should -Be 0
        $script:MasterRequiredScopes.Count | Should -Be 8
        $script:MemberRequiredScopes.Count | Should -Be 5
        @($script:MasterRequiredScopes + $script:MemberRequiredScopes | Where-Object { $_ -like '*RoleManagementPolicy*' }).Count | Should -Be 0
    }

    It 'touches files only to read the configuration and to append to the log' {
        $fileCommands = @(
            'Get-Content', 'Set-Content', 'Add-Content', 'Out-File', 'Get-ChildItem', 'Import-Csv', 'Export-Csv', 'Import-Clixml',
            'Export-Clixml', 'New-Item', 'Remove-Item', 'Copy-Item', 'Move-Item', 'Tee-Object'
        )
        $found = foreach ($node in $script:Ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] }, $true)) {
            $name = $node.GetCommandName()

            if ($name -in $fileCommands) {
                $parent = $node.Parent

                while ($null -ne $parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
                    $parent = $parent.Parent
                }

                '{0} in {1}' -f $name, $parent.Name
            }
        }
        $staticFileCalls = $script:Ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.InvokeMemberExpressionAst] -and
                $n.Expression -is [System.Management.Automation.Language.TypeExpressionAst] -and
                $n.Expression.TypeName.FullName -like 'System.IO.File*'
            }, $true)

        @($found | Sort-Object) | Should -Be @('Add-Content in Write-Log', 'Get-Content in Read-GovernanceConfiguration')
        $staticFileCalls.Count | Should -Be 0
    }
}

Describe 'Import-GovernanceEngine' {
    BeforeEach {
        $script:ModuleFolder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('engine-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:ModuleFolder

        foreach ($name in $script:EngineRequiredFiles) {
            $null = New-Item -ItemType File -Path (Join-Path -Path $script:ModuleFolder -ChildPath $name)
        }

        Mock Import-Module {}
    }

    AfterEach {
        Remove-Item -LiteralPath $script:ModuleFolder -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'names the missing file and says where to get the module: <_>' -ForEach @(
        'AzureApiEngine.psd1'
        'AzureApiEngine.dll'
        'Microsoft.Identity.Client.dll'
        'Microsoft.IdentityModel.Abstractions.dll'
    ) {
        Remove-Item -LiteralPath (Join-Path -Path $script:ModuleFolder -ChildPath $_)
        $missing = $_

        $failure = $null

        try {
            Import-GovernanceEngine -Path $script:ModuleFolder
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match ([regex]::Escape("Die Datei '$missing' fehlt"))
        $failure | Should -Match 'stellt Lennart bereit'
        $failure | Should -Match ([regex]::Escape((Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine')))
        $failure | Should -Match '-EngineModulePath'
        $failure | Should -Match 'Unblock-File'
        $failure | Should -Match 'baut oder lädt nichts herunter'
        Should -Invoke Import-Module -Times 0 -Exactly
    }

    It 'names the manifest and the three DLLs and no path of this repository' {
        $failure = $null

        try {
            Import-GovernanceEngine -Path (Join-Path -Path $script:ModuleFolder -ChildPath 'nicht-vorhanden')
        }
        catch {
            $failure = $_.Exception.Message
        }

        foreach ($name in $script:EngineRequiredFiles) {
            $failure | Should -Match ([regex]::Escape($name))
        }

        # Der Standardordner neben dem Skript ist das Ziel der Ablage; er darf in der Meldung stehen.
        $defaultFolder = Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine'
        $remaining = $failure.Replace($defaultFolder, '<Standardordner>').Replace($script:ModuleFolder, '<Ordner>')

        $remaining | Should -Match 'Lennart'
        $remaining | Should -Not -Match '(?i)azureapiengine-main|[\\/]src[\\/]|[\\/]ps[\\/]|Repository|Quellcode|Engine-Quelle|dieses Repo'
    }

    It 'stops with the same hint when the path does not exist' {
        $missingPath = Join-Path -Path $script:ModuleFolder -ChildPath 'nicht-vorhanden'

        { Import-GovernanceEngine -Path $missingPath } | Should -Throw -ExpectedMessage '*existiert nicht*stellt Lennart bereit*'
        Should -Invoke Import-Module -Times 0 -Exactly
    }

    It 'imports the manifest from a folder' {
        Import-GovernanceEngine -Path $script:ModuleFolder

        $manifest = Join-Path -Path $script:ModuleFolder -ChildPath 'AzureApiEngine.psd1'
        Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { $Name -eq $manifest -and $PassThru -and -not $Force }
    }

    It 'imports the manifest when the path points to the .psd1 file' {
        $manifest = Join-Path -Path $script:ModuleFolder -ChildPath 'AzureApiEngine.psd1'

        Import-GovernanceEngine -Path $manifest

        Should -Invoke Import-Module -Times 1 -Exactly -ParameterFilter { $Name -eq $manifest -and $PassThru -and -not $Force }
    }

    It 'reports an import failure with the Unblock-File hint and without a token' {
        $script:Jwt = New-TestAccessToken -Claims @{ tid = $script:MemberId }
        Mock Import-Module { throw "Blockiert Bearer $script:Jwt" }

        $failure = $null

        try {
            Import-GovernanceEngine -Path $script:ModuleFolder
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'Unblock-File'
        $failure | Should -Not -Match ([regex]::Escape($script:Jwt))
    }
}

Describe 'Engine life cycle' {
    BeforeEach {
        Mock Write-Log {}
        $script:StartedEngine = [pscustomobject]@{ Name = 'engine' }
        $script:Captured = $null
        Mock New-AzureApiEngine {
            $script:Captured = [pscustomobject]@{
                Policy           = $RetryPolicyConfig
                DisableBatch     = [bool] $DisableBatch
                ValueFlattening  = $ValueFlattening
                PagingMode       = $PagingMode
                FullErrorSummary = [bool] $FullErrorSummary
            }
            $script:StartedEngine
        }
        Mock Start-AzureApiEngine {}
        Mock Stop-AzureApiEngine {}
        Mock Remove-AzureApiEngine {}
    }

    It 'creates the engine with one attempt, no retry rules and the Graph page shape' {
        $engine = New-GovernanceEngine
        $expectedType = (Get-GovernanceEngineCommand -Name 'New-AzureApiEngine').Parameters['RetryPolicyConfig'].ParameterType

        $engine | Should -Be $script:StartedEngine
        ($script:Captured.Policy.GetType() -eq $expectedType) | Should -BeTrue
        $script:Captured.Policy.DefaultMaxAttempts | Should -Be 1
        $script:Captured.Policy.Rules.Count | Should -Be 0
        $script:Captured.DisableBatch | Should -BeTrue
        $script:Captured.ValueFlattening | Should -Be 'NoFlatten'
        $script:Captured.PagingMode | Should -Be 'Manual'
        $script:Captured.FullErrorSummary | Should -BeTrue
        Should -Invoke Start-AzureApiEngine -Times 1 -Exactly -ParameterFilter { $Engine -eq $script:StartedEngine }
    }

    It 'does not define a Pester retry policy type in the AzureApiEngine namespace' {
        ('AzureApiEngine.AzureApiRetryPolicyConfig' -as [type]) | Should -BeNullOrEmpty
    }

    It 'reports both assemblies and locations when retry policy type identity differs' {
        $expectedType = 'GovernanceHandshakeTests.AzureApiRetryPolicyConfig' -as [type]
        $failure = $null

        try {
            Assert-GovernanceTypeIdentity -Value ([object]::new()) -ExpectedType $expectedType
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'GovernanceHandshakeTests.AzureApiRetryPolicyConfig'
        $failure | Should -Match 'System.Object'
        [regex]::Matches($failure, 'Location=').Count | Should -Be 2
    }

    It 'rejects CommandInfo from another module before creating an engine' {
        $previousModule = $script:GovernanceEngineModule
        $previousDirectory = $script:GovernanceEngineModuleDirectory
        $previousCommands = $script:GovernanceEngineCommands
        $wrongCommand = Get-Command -Name 'New-AzureApiEngine' -CommandType Function
        $script:GovernanceEngineModuleDirectory = 'C:\expected\AzureApiEngine'
        $script:GovernanceEngineModule = [pscustomobject]@{
            Name       = 'AzureApiEngine'
            ModuleBase = $script:GovernanceEngineModuleDirectory
        }
        $script:GovernanceEngineCommands = @{
            'New-AzureApiEngine' = $wrongCommand
        }

        try {
            { New-GovernanceEngine } |
                Should -Throw -ExpectedMessage '*stammt nicht aus dem importierten AzureApiEngine-Modul*Engine wird nicht erstellt*'
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
            Should -Invoke Start-AzureApiEngine -Times 0 -Exactly
        }
        finally {
            $script:GovernanceEngineModule = $previousModule
            $script:GovernanceEngineModuleDirectory = $previousDirectory
            $script:GovernanceEngineCommands = $previousCommands
        }
    }

    It 'uses compiled CommandInfo with a dynamic same-named type and global command shadows in a child process' {
        $childScript = @'
$ErrorActionPreference = 'Stop'
$handshakePath = '__HANDSHAKE_PATH__'
$engineModulePath = '__ENGINE_MODULE_PATH__'

Add-Type -TypeDefinition 'namespace AzureApiEngine { public class AzureApiRetryPolicyConfig { public string Origin { get; set; } } }'
function global:New-AzureApiEngine { throw 'shadow New-AzureApiEngine was invoked' }
function global:Start-AzureApiEngine { throw 'shadow Start-AzureApiEngine was invoked' }
function global:Stop-AzureApiEngine { throw 'shadow Stop-AzureApiEngine was invoked' }
function global:Remove-AzureApiEngine { throw 'shadow Remove-AzureApiEngine was invoked' }
function global:Connect-AzureApiEngine { throw 'shadow Connect-AzureApiEngine was invoked' }
function global:Invoke-AzureApiRequest { throw 'shadow Invoke-AzureApiRequest was invoked' }
function global:Resolve-AzureTenantId { throw 'shadow Resolve-AzureTenantId was invoked' }

. $handshakePath -GoverningTenantFqdn 'governing.example.com'
$dynamicType = 'AzureApiEngine.AzureApiRetryPolicyConfig' -as [type]
Import-GovernanceEngine -Path $engineModulePath
$command = Get-GovernanceEngineCommand -Name 'New-AzureApiEngine'
$parameterType = $command.Parameters['RetryPolicyConfig'].ParameterType
$policy = [System.Activator]::CreateInstance($parameterType)
Assert-GovernanceTypeIdentity -Value $policy -ExpectedType $parameterType
$engine = $null

try {
    $engine = New-GovernanceEngine
    [pscustomobject]@{
        DynamicAssemblyIsFileless = [string]::IsNullOrWhiteSpace($dynamicType.Assembly.Location)
        DynamicAndParameterSame = $dynamicType -eq $parameterType
        PolicyUsesParameterType = $policy.GetType() -eq $parameterType
        CommandType = [string] $command.CommandType
        CommandSource = $command.Source
        ExactModule = [object]::ReferenceEquals($command.Module, $script:GovernanceEngineModule)
        ParameterLocationEndsInDll = $parameterType.Assembly.Location.EndsWith(
            'AzureApiEngine.dll',
            [System.StringComparison]::OrdinalIgnoreCase
        )
        EngineType = $engine.GetType().FullName
    } | ConvertTo-Json -Compress
}
finally {
    if ($null -ne $engine) {
        Stop-GovernanceEngine -Engine $engine
    }
}
'@
        $childScript = $childScript.Replace(
            '__HANDSHAKE_PATH__',
            $script:HandshakePath.Replace("'", "''")
        )
        $childScript = $childScript.Replace(
            '__ENGINE_MODULE_PATH__',
            (Join-Path -Path $PSScriptRoot -ChildPath 'AzureApiEngine').Replace("'", "''")
        )
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($childScript))
        $output = & (Get-Process -Id $PID).Path -NoProfile -NonInteractive -EncodedCommand $encoded
        $LASTEXITCODE | Should -Be 0
        $result = $output | Select-Object -Last 1 | ConvertFrom-Json

        $result.DynamicAssemblyIsFileless | Should -BeTrue
        $result.DynamicAndParameterSame | Should -BeFalse
        $result.PolicyUsesParameterType | Should -BeTrue
        $result.CommandType | Should -BeExactly 'Cmdlet'
        $result.CommandSource | Should -BeExactly 'AzureApiEngine'
        $result.ExactModule | Should -BeTrue
        $result.ParameterLocationEndsInDll | Should -BeTrue
        $result.EngineType | Should -BeExactly 'AzureApiEngine.AzureApiEngine'
    }

    It 'releases the engine when it cannot be started' {
        Mock Start-AzureApiEngine { throw 'start failed' }

        { New-GovernanceEngine } | Should -Throw -ExpectedMessage 'start failed'

        Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
    }

    It 'stops and removes the engine' {
        Stop-GovernanceEngine -Engine $script:StartedEngine

        Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly -ParameterFilter { $TimeoutSeconds -eq 30 }
        Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
    }

    It 'still removes the engine when stopping fails and does not throw' {
        Mock Stop-AzureApiEngine { throw 'stop failed' }

        { Stop-GovernanceEngine -Engine $script:StartedEngine } | Should -Not -Throw

        Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq 'WARN' -and $Message -like '*stop failed*' }
    }

    It 'ignores a missing engine' {
        { Stop-GovernanceEngine -Engine $null } | Should -Not -Throw

        Should -Invoke Stop-AzureApiEngine -Times 0 -Exactly
    }
}

Describe 'Resolve-GovernanceTenantId' {
    It 'returns the tenant ID as lower-case GUID' {
        Mock Resolve-AzureTenantId { '00000000-0000-0000-0000-0000000000B2' }

        Resolve-GovernanceTenantId -Tenant 'member.example.com' | Should -BeExactly $script:MemberId
        Should -Invoke Resolve-AzureTenantId -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'member.example.com' }
    }

    It 'returns nothing for a name that is neither FQDN nor GUID without calling the engine' {
        Mock Resolve-AzureTenantId { $script:MemberId }

        Resolve-GovernanceTenantId -Tenant 'not a tenant!' | Should -BeNullOrEmpty
        Should -Invoke Resolve-AzureTenantId -Times 0 -Exactly
    }

    It 'returns nothing when the engine finds no tenant ID or fails' {
        Mock Resolve-AzureTenantId {}
        Resolve-GovernanceTenantId -Tenant 'unknown.example.com' | Should -BeNullOrEmpty

        Mock Resolve-AzureTenantId { throw 'offline' }
        Resolve-GovernanceTenantId -Tenant 'unknown.example.com' | Should -BeNullOrEmpty
    }
}

Describe 'Assert-MemberLimit' {
    It 'accepts 20 Members' {
        { Assert-MemberLimit -Member (1..20 | ForEach-Object { "m$_.example.com" }) } | Should -Not -Throw
    }

    It 'stops above 20 Members with a clear message' {
        $members = 1..21 | ForEach-Object { "m$_.example.com" }

        { Assert-MemberLimit -Member $members } |
            Should -Throw -ExpectedMessage '*21 Member*höchstens 20*Arbeitsspeicher*mehrere Läufe*'
    }

    It 'defaults to a limit of 20' {
        $script:MaximumMembersPerRun | Should -Be 20
    }
}

Describe 'Token claims' {
    It 'decodes the claims in memory' {
        $expires = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
        $claims = @{
            tid  = $script:MemberId
            upn  = 'admin@member.example.com'
            scp  = 'User.Read TenantGovernance-Invitation.ReadWrite.All'
            wids = @('11111111-1111-1111-1111-111111111111')
            iat  = $expires - 3600
            exp  = $expires
        }

        $result = ConvertFrom-AccessToken -AccessToken (New-TestAccessToken -Claims $claims)

        $result.TenantId | Should -Be $script:MemberId
        $result.Account | Should -Be 'admin@member.example.com'
        $result.Scopes | Should -Be @('User.Read', 'TenantGovernance-Invitation.ReadWrite.All')
        $result.Wids | Should -Be @('11111111-1111-1111-1111-111111111111')
        $result.IsDelegated | Should -BeTrue
        ([DateTimeOffset] $result.Expires).ToUnixTimeSeconds() | Should -Be $expires
        $result.Expires.Kind | Should -Be ([DateTimeKind]::Utc)
    }

    It 'does not treat an application token as delegated' {
        $claims = @{ tid = $script:MemberId; idtyp = 'app'; roles = @('Directory.Read.All') }

        (ConvertFrom-AccessToken -AccessToken (New-TestAccessToken -Claims $claims)).IsDelegated | Should -BeFalse
    }

    It 'takes the home tenant of the account from the claim idp, whatever the case' {
        $claims = @{ tid = $script:MemberId; upn = 'tech@master.example.com'; scp = 'User.Read'; idp = "https://sts.windows.net/$($script:MasterId.ToUpperInvariant())/" }

        $result = ConvertFrom-AccessToken -AccessToken (New-TestAccessToken -Claims $claims)

        $result.TenantId | Should -Be $script:MemberId
        $result.HomeTenantId | Should -BeExactly $script:MasterId
    }

    It 'takes the tenant of the token as home tenant when there is no idp' {
        $claims = @{ tid = $script:MemberId; upn = 'admin@member.example.com'; scp = 'User.Read' }

        (ConvertFrom-AccessToken -AccessToken (New-TestAccessToken -Claims $claims)).HomeTenantId | Should -Be $script:MemberId
    }

    It 'leaves the home tenant empty when idp names no tenant (for example a Microsoft account)' {
        $claims = @{ tid = $script:MemberId; upn = 'guest@live.com'; scp = 'User.Read'; idp = 'live.com' }

        (ConvertFrom-AccessToken -AccessToken (New-TestAccessToken -Claims $claims)).HomeTenantId | Should -BeExactly ''
    }

    It 'never carries the claim idp or the token itself in the claims object' {
        $token = New-TestAccessToken -Claims @{ tid = $script:MemberId; upn = 'tech@master.example.com'; scp = 'User.Read'; idp = "https://sts.windows.net/$script:MasterId/" }

        $json = ConvertFrom-AccessToken -AccessToken $token | ConvertTo-Json -Depth 3

        $json | Should -Not -Match ([regex]::Escape($token))
        $json | Should -Not -Match 'sts\.windows\.net'
    }

    It 'falls back to another account claim' {
        $claims = @{ tid = $script:MemberId; preferred_username = 'user@member.example.com'; scp = 'User.Read' }

        (ConvertFrom-AccessToken -AccessToken (New-TestAccessToken -Claims $claims)).Account | Should -Be 'user@member.example.com'
    }

    It 'reports an unreadable token without echoing it' {
        $failure = $null

        try {
            ConvertFrom-AccessToken -AccessToken 'geheim.kein-base64'
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'kein lesbares Payload-Segment'
        $failure | Should -Not -Match 'geheim'
    }

    It 'asks the cached MSAL client for the token of the normalized tenant without a prompt hint' {
        $token = New-TestAccessToken -Claims @{ tid = $script:MemberId; upn = 'a@member.example.com'; scp = 'User.Read' }
        $engine = New-FakeEngine -Token $token

        $claims = Get-EngineTokenClaims -Engine $engine -TenantId $script:MemberId.ToUpperInvariant()

        $claims.TenantId | Should -Be $script:MemberId
        $engine.Msal.Calls.Count | Should -Be 1
        $engine.Msal.Calls[0].TenantId | Should -BeExactly $script:MemberId
        $engine.Msal.Calls[0].ClientId | Should -Be $script:GraphCliClientId
        $engine.Msal.Calls[0].Scopes | Should -Be @('https://graph.microsoft.com/.default')
    }

    It 'returns nothing when the engine holds no token' {
        Get-EngineTokenClaims -Engine (New-FakeEngine) -TenantId $script:MemberId | Should -BeNullOrEmpty
    }

    It 'passes a true null redirect URI for the cached read, so the engine finds its own MSAL client' {
        $engine = New-FakeEngine -Token (New-SignInToken)

        $result = Request-EngineToken -Engine $engine -TenantId $script:MemberId

        $result.Claims.TenantId | Should -Be $script:MemberId
        $result.Entry.Token | Should -Not -BeNullOrEmpty
        $engine.Msal.Calls[0].RedirectUri | Should -BeOfType ([System.Management.Automation.Language.NullString])
    }

    It 'uses another redirect URI string for the second sign-in, which selects a new MSAL client' {
        $engine = New-FakeEngine -Token (New-SignInToken)

        Request-EngineToken -Engine $engine -TenantId $script:MemberId -NewClient | Out-Null

        $engine.Msal.Calls[0].RedirectUri | Should -BeExactly 'http://localhost'
        $engine.Msal.Calls[0].TenantId | Should -BeExactly $script:MemberId
        $engine.Msal.Calls[0].ClientId | Should -Be $script:GraphCliClientId
        $engine.Stored.Count | Should -Be 0
    }

    It 'returns nothing and stores nothing when the new sign-in yields no token' {
        $engine = New-FakeEngine

        Request-EngineToken -Engine $engine -TenantId $script:MemberId -NewClient | Should -BeNullOrEmpty
        $engine.Stored.Count | Should -Be 0
    }
}

Describe 'Assert-TokenIdentity' {
    BeforeEach {
        $script:RequiredScopes = @('User.Read', 'TenantGovernance-Invitation.ReadWrite.All')
        $script:Identity = @{
            Claims           = New-TestClaims -Scopes $script:RequiredScopes
            ExpectedTenantId = $script:MemberId
            TenantFqdn       = 'member.example.com'
            RequiredScopes   = $script:RequiredScopes
        }
    }

    It 'accepts a delegated token of the expected tenant with all scopes' {
        { Assert-TokenIdentity @script:Identity } | Should -Not -Throw
    }

    It 'compares tenant IDs and accounts without regard to case' {
        $script:Identity.Claims.TenantId = $script:MemberId.ToUpperInvariant()
        $script:Identity.ExpectedAccount = 'ADMIN@MEMBER.EXAMPLE.COM'

        { Assert-TokenIdentity @script:Identity } | Should -Not -Throw
    }

    It 'stops when the token belongs to another tenant' {
        $script:Identity.Claims.TenantId = '00000000-0000-0000-0000-0000000000c3'

        { Assert-TokenIdentity @script:Identity } |
            Should -Throw -ExpectedMessage "*Tenant 00000000-0000-0000-0000-0000000000c3; erwartet wird member.example.com ($script:MemberId)*"
    }

    It 'stops when the token has no tenant claim' {
        $script:Identity.Claims.TenantId = ''

        { Assert-TokenIdentity @script:Identity } | Should -Throw -ExpectedMessage '*(unbekannt)*'
    }

    It 'stops when a Member signs in to the Master tenant' {
        $script:Identity.Claims.TenantId = $script:MasterId
        $script:Identity.ForbiddenTenantId = $script:MasterId

        { Assert-TokenIdentity @script:Identity } |
            Should -Throw -ExpectedMessage "*Master-Tenant $script:MasterId*Member-Tenant member.example.com*"
    }

    It 'stops for an application token' {
        $script:Identity.Claims = New-TestClaims -Scopes @() -IdType 'app'

        { Assert-TokenIdentity @script:Identity } | Should -Throw -ExpectedMessage '*kein delegiertes Token*'
    }

    It 'stops when the token has no account' {
        $script:Identity.Claims.Account = ''

        { Assert-TokenIdentity @script:Identity } | Should -Throw -ExpectedMessage '*keine Kontokennung*'
    }

    It 'stops when the second sign-in uses another account' {
        $script:Identity.ExpectedAccount = 'first@member.example.com'

        { Assert-TokenIdentity @script:Identity } |
            Should -Throw -ExpectedMessage "*als 'admin@member.example.com'*dasselbe Konto 'first@member.example.com'*"
    }

    It 'names tenant, account and every missing scope as a prerequisite' {
        $script:Identity.Claims = New-TestClaims -Scopes @('User.Read')

        $expectedMessage = '*Voraussetzung nicht erfüllt*member.example.com*admin@member.example.com*TenantGovernance-Invitation.ReadWrite.All*fordert sie nicht an*'

        { Assert-TokenIdentity @script:Identity } | Should -Throw -ExpectedMessage $expectedMessage
    }
}

Describe 'Connect-GovernanceTenant' {
    BeforeEach {
        $script:ActiveSession = $null
        $script:GovernanceAuthenticationContexts = @{}
        $script:ClaimsToReturn = New-TestClaims -Scopes @('User.Read', 'TenantGovernance-Invitation.ReadWrite.All')
        Mock Write-Log {}
        Mock Connect-AzureApiEngine {
            [pscustomobject]@{ EffectiveTenant = $TenantId; Account = 'admin@member.example.com'; ExpiresAt = [datetimeoffset]::UtcNow.AddHours(1) }
        }
        Mock Get-EngineTokenClaims { $script:ClaimsToReturn }
        Mock Invoke-AzureApiRequest {}
        $script:Session = New-TestSession -Kind Member
    }

    It 'signs in interactively without hints, prints the account and tenant and records them' {
        Connect-GovernanceTenant -Session $script:Session

        $script:Session.Account | Should -Be 'admin@member.example.com'
        $script:Session.Claims | Should -Be $script:ClaimsToReturn
        $script:Session.SignInCount | Should -Be 1
        Should -Invoke Connect-AzureApiEngine -Times 1 -Exactly -ParameterFilter {
            $TenantId -eq $script:MemberId -and
            $ClientId -eq $script:GraphCliClientId -and
            -not $PSBoundParameters.ContainsKey('LoginHint') -and
            $ForceAccountSelection -and
            -not $PSBoundParameters.ContainsKey('Scopes') -and
            -not $PSBoundParameters.ContainsKey('RedirectUri')
        }
        Should -Invoke Get-EngineTokenClaims -Times 1 -Exactly -ParameterFilter {
            $TenantId -eq $script:MemberId -and $LoginHint -eq 'admin@member.example.com'
        }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
            $Message -eq "Signed in as admin@member.example.com in $script:MemberId"
        }
        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
    }

    It 'reuses a LoginHint only when the canonical tenant ID is identical' {
        Connect-GovernanceTenant -Session $script:Session
        $script:Session.RoleName = $script:TgaName
        $script:Session.RoleEndUtc = [datetime]::UtcNow.AddHours(1)
        $script:Session.RoleActivationId = 'activation-context'
        $script:Session.RoleActivationStatus = 'Provisioned'
        $script:Session.RoleActivationRoleDefinitionId = $script:TgaId
        $script:Session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-5)
        $script:Session.RoleActivationEndUtc = $script:Session.RoleEndUtc
        Save-GovernanceAuthenticationContext -Session $script:Session

        $sameTenant = New-TestSession -Kind Member
        $otherTenantId = '00000000-0000-0000-0000-0000000000d2'
        $otherTenant = New-GovernanceSession -Kind Member -Engine (New-FakeEngine) -TenantFqdn 'other-member.example.com' -TenantId $otherTenantId -RequiredScopes $script:MemberRequiredScopes

        $sameTenant.SessionKey | Should -BeExactly "Member::$script:MemberId"
        $sameTenant.AuthenticationContextState | Should -BeExactly 'Reused'
        $sameTenant.LoginHint | Should -BeExactly 'admin@member.example.com'
        $sameTenant.ForceAccountSelection | Should -BeFalse
        $sameTenant.ExpectedAccount | Should -BeExactly 'admin@member.example.com'
        $sameTenant.RoleName | Should -BeExactly ''
        $sameTenant.RoleEndUtc | Should -BeNullOrEmpty
        $sameTenant.RoleActivationId | Should -BeExactly 'activation-context'
        $sameTenant.RoleActivationStatus | Should -BeExactly 'Provisioned'
        $sameTenant.RoleActivationRoleDefinitionId | Should -BeExactly $script:TgaId
        $sameTenant.RoleActivationEndUtc | Should -BeExactly $script:Session.RoleEndUtc
        $otherTenant.SessionKey | Should -BeExactly "Member::$otherTenantId"
        $otherTenant.AuthenticationContextState | Should -BeExactly 'New'
        $otherTenant.LoginHint | Should -BeExactly ''
        $otherTenant.AuthenticationHintSupplied | Should -BeFalse
        $otherTenant.ForceAccountSelection | Should -BeTrue
        $otherTenant.RoleActivationId | Should -BeNullOrEmpty
        $otherTenant.RoleActivationStatus | Should -BeNullOrEmpty
        $masterTenant = New-GovernanceSession -Kind Master -Engine (New-FakeEngine) -TenantFqdn 'master.example.com' -TenantId $script:MasterId -RequiredScopes $script:MasterRequiredScopes
        $masterTenant.SessionKey | Should -BeExactly "Master::$script:MasterId"
        $masterTenant.LoginHint | Should -BeExactly ''

        $stored = Get-GovernanceAuthenticationContext -SessionKey $sameTenant.SessionKey
        $stored.Account | Should -BeExactly 'admin@member.example.com'
        $stored.RoleName | Should -BeExactly $script:TgaName
        $stored.RoleEndUtc | Should -BeExactly $script:Session.RoleEndUtc
        $stored.RoleActivationId | Should -BeExactly 'activation-context'
        $stored.RoleActivationStatus | Should -BeExactly 'Provisioned'
        @($stored.PSObject.Properties.Name | Where-Object {
                $_ -match 'AccessToken|RefreshToken|Authorization'
            }).Count | Should -Be 0

        Connect-GovernanceTenant -Session $sameTenant

        Should -Invoke Connect-AzureApiEngine -ParameterFilter {
            $TenantId -eq $script:MemberId -and $LoginHint -eq 'admin@member.example.com' -and -not $ForceAccountSelection
        }
    }

    It 'rejects a mismatched effective Engine tenant before reading or sending Graph data' {
        Mock Connect-AzureApiEngine {
            [pscustomobject]@{
                EffectiveTenant = '00000000-0000-0000-0000-0000000000d9'
                Account         = 'admin@member.example.com'
            }
        }

        { Connect-GovernanceTenant -Session $script:Session } |
            Should -Throw -ExpectedMessage '*effektiven Tenant*erwartet wird*'

        Should -Invoke Get-EngineTokenClaims -Times 0 -Exactly
        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
    }

    It 'prints that the sign-in did not complete when no token comes back' {
        Mock Get-EngineTokenClaims {}

        { Connect-GovernanceTenant -Session $script:Session } | Should -Throw -ExpectedMessage '*nicht abgeschlossen*kein Token*'

        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
            $Level -eq 'WARN' -and $Message -eq 'Sign-in did not complete for member.example.com'
        }
        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        $script:Session.Claims | Should -BeNullOrEmpty
    }

    It 'prints the notice before the browser opens and the line "Tenant geprüft" only after the checks' {
        $script:Order = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log { $script:Order.Add("LOG $Message") }
        Mock Connect-AzureApiEngine {
            $script:Order.Add('CONNECT')
            [pscustomobject]@{ EffectiveTenant = $TenantId; Account = 'admin@member.example.com'; ExpiresAt = [datetimeoffset]::UtcNow.AddHours(1) }
        }

        Connect-GovernanceTenant -Session $script:Session

        $order = @($script:Order)
        $notice = @(0..($order.Count - 1) | Where-Object { $order[$_] -like 'LOG Anmeldung am Member member.example.com: Bitte ein für diesen Member autorisiertes Konto auswählen. Zulässig sind ein lokales Member-Konto oder ein autorisiertes Master/GDAP-Konto. Ein Konto eines anderen Members wird nicht automatisch übernommen;*' })
        $connect = @(0..($order.Count - 1) | Where-Object { $order[$_] -eq 'CONNECT' })
        $signedIn = @(0..($order.Count - 1) | Where-Object { $order[$_] -eq "LOG Angemeldet admin@member.example.com $($script:ConsoleDot) Tenant geprüft $($script:ConsoleDot) 2 Scopes" })
        $notice.Count | Should -Be 1
        $connect.Count | Should -Be 1
        $signedIn.Count | Should -Be 1
        $notice[0] | Should -BeLessThan $connect[0]
        $connect[0] | Should -BeLessThan $signedIn[0]
    }

    It 'does not say that the tenant was checked when the check fails, and keeps the English line for the log file only' {
        $script:ClaimsToReturn.TenantId = '00000000-0000-0000-0000-0000000000c3'

        { Connect-GovernanceTenant -Session $script:Session } | Should -Throw

        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like 'Angemeldet *Tenant geprüft*' }
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like 'Signed in as *' -and $Detail }
    }

    It 'counts every sign-in by kind for the summary' {
        $script:SignInTotals = @{ Master = 0; Member = 0 }

        Connect-GovernanceTenant -Session $script:Session

        $script:SignInTotals.Member | Should -Be 1
        $script:SignInTotals.Master | Should -Be 0
    }

    It 'treats a cancelled browser sign-in as not completed' {
        Mock Connect-AzureApiEngine { throw 'authentication_canceled: user canceled authentication' }

        { Connect-GovernanceTenant -Session $script:Session } |
            Should -Throw -ExpectedMessage '*nicht abgeschlossen*authentication_canceled*'

        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq 'Sign-in did not complete for member.example.com' }
    }

    It 'stops before any Graph call when the token belongs to another tenant but still prints who signed in' {
        $script:ClaimsToReturn.TenantId = '00000000-0000-0000-0000-0000000000c3'

        { Connect-GovernanceTenant -Session $script:Session } | Should -Throw -ExpectedMessage '*erwartet wird member.example.com*'

        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
            $Message -eq 'Signed in as admin@member.example.com in 00000000-0000-0000-0000-0000000000c3'
        }
        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        $script:Session.Claims | Should -BeNullOrEmpty
    }

    It 'rejects a Member that signed in to the Master tenant' {
        $script:ClaimsToReturn.TenantId = $script:MasterId

        { Connect-GovernanceTenant -Session $script:Session } | Should -Throw -ExpectedMessage '*Master-Tenant*'

        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
    }

    It 'stops on missing scopes with a prerequisite message and does not ask for consent' {
        $script:ClaimsToReturn = New-TestClaims -Scopes @('User.Read')

        { Connect-GovernanceTenant -Session $script:Session } |
            Should -Throw -ExpectedMessage '*Voraussetzung nicht erfüllt*member.example.com*admin@member.example.com*TenantGovernance-Invitation.ReadWrite.All*'

        Should -Invoke Connect-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
    }

    It 'does not let a token reach the log or the error text' {
        $script:Jwt = New-TestAccessToken -Claims @{ tid = $script:MemberId; scp = 'User.Read' }
        Mock Connect-AzureApiEngine { throw "Fehler Bearer $script:Jwt und $script:Jwt" }

        $failure = $null

        try {
            Connect-GovernanceTenant -Session $script:Session
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'nicht abgeschlossen'
        $failure | Should -Not -Match ([regex]::Escape($script:Jwt))
        $failure | Should -Match '<redacted'
    }
}

Describe 'Use-GovernanceSession' {
    BeforeEach {
        $script:ActiveSession = $null
    }

    It 'makes the session active inside the script block and returns its output' {
        $session = New-TestSession -Kind Master

        $result = Use-GovernanceSession -Session $session -ScriptBlock { $script:ActiveSession.TenantId }

        $result | Should -Be $script:MasterId
        $script:ActiveSession | Should -BeNullOrEmpty
    }

    It 'restores the previous session after an error' {
        $master = New-TestSession -Kind Master
        $member = New-TestSession -Kind Member

        {
            Use-GovernanceSession -Session $master -ScriptBlock {
                Use-GovernanceSession -Session $member -ScriptBlock { throw 'Fehler im Member' }
            }
        } | Should -Throw -ExpectedMessage 'Fehler im Member'

        $script:ActiveSession | Should -BeNullOrEmpty
    }

    It 'restores the outer session after a nested session' {
        $master = New-TestSession -Kind Master
        $member = New-TestSession -Kind Member
        $seen = [System.Collections.Generic.List[string]]::new()

        Use-GovernanceSession -Session $master -ScriptBlock {
            $seen.Add($script:ActiveSession.Kind)
            Use-GovernanceSession -Session $member -ScriptBlock { $seen.Add($script:ActiveSession.Kind) }
            $seen.Add($script:ActiveSession.Kind)
        }

        $seen | Should -Be @('Master', 'Member', 'Master')
    }

    It 'rejects an object that is no governance session' {
        { Use-GovernanceSession -Session ([pscustomobject]@{ Name = 'x' }) -ScriptBlock {} } |
            Should -Throw -ExpectedMessage "*Eigenschaft 'Engine' fehlt*"
    }

    It 'starts a session without a role and without any sign-in' {
        $session = New-TestSession -Kind Member

        $session.RoleName | Should -Be ''
        $session.RoleDefinitionId | Should -Be ''
        $session.RoleActivated | Should -BeFalse
        $session.RoleEndUtc | Should -BeNullOrEmpty
        $session.RoleReady | Should -BeFalse
        $session.RoleSkippedByWhatIf | Should -BeFalse
        $session.SignInCount | Should -Be 0
    }

    It 'accepts only the session that is active' {
        $script:Master = New-TestSession -Kind Master
        $script:Member = New-TestSession -Kind Member
        $script:Outcome = [System.Collections.Generic.List[string]]::new()

        { Assert-ActiveSession -Session $script:Master } | Should -Throw -ExpectedMessage '*master.example.com*Use-GovernanceSession*'

        Use-GovernanceSession -Session $script:Master -ScriptBlock {
            Assert-ActiveSession -Session $script:Master
            $script:Outcome.Add('Master')

            try {
                Assert-ActiveSession -Session $script:Member
            }
            catch {
                $script:Outcome.Add('Member abgelehnt')
            }
        }

        $script:Outcome | Should -Be @('Master', 'Member abgelehnt')
    }
}

Describe 'Invoke-Graph' {
    BeforeEach {
        $script:ActiveSession = $null
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        $script:CallCount = 0
        $script:Responses = @(New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'x' }))
        Mock Write-Log {}
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        Mock Invoke-AzureApiRequest {
            $index = [Math]::Min($script:CallCount, $script:Responses.Count - 1)
            $script:CallCount++
            $script:Responses[$index]
        }
        $script:Session = New-TestSession -Kind Master
        $script:InvitationsUri = $script:InvitationsEndpoint + '?$filter=governedTenantId eq ''x'''
    }

    Context 'session guard' {
        It 'stops with an error and sends nothing when no session is active' {
            { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me' } |
                Should -Throw -ExpectedMessage '*ohne aktive Governance-Sitzung*Use-GovernanceSession*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It 'stops again after the session scope has ended' {
            Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me' } | Out-Null

            { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me' } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
        }
    }

    Context 'request' {
        It 'sends the request through the engine for the tenant of the active session' {
            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'
            }

            $result.id | Should -Be 'x'
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter {
                $Engine -eq $script:Session.Engine -and
                $TenantId -eq $script:MasterId -and
                $Url -eq 'https://graph.microsoft.com/v1.0/me' -and
                $Method -eq 'GET' -and
                $TimeoutSeconds -eq 60 -and
                -not $PSBoundParameters.ContainsKey('Body')
            }
        }

        It 'handles an engine response of null without accessing Count on null' {
            Mock Invoke-AzureApiRequest {}

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'
                }
            } | Should -Throw -ExpectedMessage '*keine Antwort*'
        }

        It 'handles an explicitly empty engine response array without accessing Count on the unwrapped value' {
            Mock Invoke-AzureApiRequest { return @() }

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'
                }
            } | Should -Throw -ExpectedMessage '*keine Antwort*'
        }

        It 'normalizes one extended System.Object engine result whose own Count property is absent' {
            $singleResult = [object]::new()
            $singleResult | Add-Member -MemberType NoteProperty -Name Success -Value $true
            $singleResult | Add-Member -MemberType NoteProperty -Name StatusCode -Value 200
            $singleResult | Add-Member -MemberType NoteProperty -Name Body -Value ([pscustomobject]@{ id = 'countless' })
            $singleResult | Add-Member -MemberType NoteProperty -Name Error -Value ''
            $singleResult | Add-Member -MemberType NoteProperty -Name Headers -Value @{}
            $script:SingleEngineResult = $singleResult
            Mock Invoke-AzureApiRequest { $script:SingleEngineResult }

            { $singleResult.Count } | Should -Throw -ExpectedMessage '*Count*'
            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'
            }

            $result.id | Should -Be 'countless'
        }

        It 'normalizes multiple engine result objects and keeps the first result' {
            $script:FirstEngineResult = New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'first' })
            $script:SecondEngineResult = New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'second' })
            Mock Invoke-AzureApiRequest {
                $script:FirstEngineResult
                $script:SecondEngineResult
            }

            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'
            }

            $result.id | Should -Be 'first'
        }

        It 'lets a same-named Pester mock intercept the local Invoke-MgGraphRequest compatibility boundary' {
            Mock Invoke-MgGraphRequest { [pscustomobject]@{ Source = 'Pester' } }

            $result = Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'

            $result.Source | Should -Be 'Pester'
            Should -Invoke Invoke-MgGraphRequest -Times 1 -Exactly
            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It 'resolves the production graph transport to the local AzureApiEngine implementation in Engine.ps1' {
            $transport = Get-Command -Name Invoke-MgGraphRequest -CommandType Function -ErrorAction Stop

            $transport.CommandType | Should -Be ([System.Management.Automation.CommandTypes]::Function)
            [System.IO.Path]::GetFullPath($transport.ScriptBlock.File) |
                Should -Be ([System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'GovernanceToolkit\Engine.ps1')))
            $transport.ModuleName | Should -BeNullOrEmpty
        }

        It 'uses the local engine-backed Invoke-MgGraphRequest despite a same-named global function' {
            Set-Item -Path 'Function:\global:Invoke-MgGraphRequest' -Value {
                throw 'global Invoke-MgGraphRequest shadow was invoked'
            }

            try {
                $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me'
                }
            }
            finally {
                Remove-Item -Path 'Function:\global:Invoke-MgGraphRequest' -ErrorAction SilentlyContinue
            }

            $result.id | Should -Be 'x'
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
        }

        It 'returns a normal deserialized GET /v1.0/me response through Get-SignedInPrincipalId' {
            $me = [pscustomobject]@{
                id                = '11111111-1111-1111-1111-111111111111'
                userPrincipalName = 'operator@example.com'
            } | ConvertTo-Json -Compress | ConvertFrom-Json
            $script:Responses = @(New-TestResult -StatusCode 200 -Body $me)

            $principal = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Get-SignedInPrincipalId
            }

            $principal.Id | Should -Be '11111111-1111-1111-1111-111111111111'
            $principal.UserPrincipalName | Should -Be 'operator@example.com'
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'GET' -and $Url -like '*/v1.0/me?*select=id,userPrincipalName*'
            }
        }

        It 'sends PATCH with the body as compact JSON and returns nothing for HTTP 204' {
            $script:Responses = @(New-TestResult -StatusCode 204)

            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method PATCH -Uri 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRequests/r1' -Body ([ordered]@{ status = 'accepted' })
            }

            $result | Should -BeNullOrEmpty
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'PATCH' -and $Body -ceq '{"status":"accepted"}'
            }
        }

        It 'sends POST with a nested body and keeps a text body as it is' {
            Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method POST -Uri 'https://graph.microsoft.com/v1.0/x' -Body ([ordered]@{ a = [ordered]@{ b = 1 } })
                Invoke-Graph -Method POST -Uri 'https://graph.microsoft.com/v1.0/x' -Body '{"fertig":true}'
            } | Out-Null

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter { $Body -ceq '{"a":{"b":1}}' }
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter { $Body -ceq '{"fertig":true}' }
        }

        It 'passes additional headers' {
            Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x' -Headers @{ ConsistencyLevel = 'eventual' }
            } | Out-Null

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter { $Headers['ConsistencyLevel'] -eq 'eventual' }
        }

        It 'sends only reads under -WhatIf' {
            $WhatIfPreference = $true

            try {
                {
                    Use-GovernanceSession -Session $script:Session -ScriptBlock {
                        Invoke-Graph -Method POST -Uri 'https://graph.microsoft.com/v1.0/x' -Body @{ a = 1 }
                    }
                } | Should -Throw -ExpectedMessage '*Unter -WhatIf*nur lesende*'

                Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly

                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x'
                } | Out-Null

                Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
            }
            finally {
                $WhatIfPreference = $false
            }
        }
    }

    Context 'selective retries' {
        It 'retries HTTP 429 with the backoff 4, 8, 16, 30, 30, 30 and stops after seven attempts' {
            $script:Responses = @(New-TestResult -StatusCode 429 -Body ([pscustomobject]@{ error = [pscustomobject]@{ code = 'TooManyRequests'; message = 'Slow down' } }))

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x' }
            } | Should -Throw -ExpectedMessage '*429*TooManyRequests*'

            Should -Invoke Invoke-AzureApiRequest -Times 7 -Exactly
            $script:Sleeps | Should -Be @(4, 8, 16, 30, 30, 30)
        }

        It 'returns the response when a retry succeeds' {
            $script:Responses = @(
                New-TestResult -StatusCode 429
                New-TestResult -StatusCode 429
                New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'ok' })
            )

            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x'
            }

            $result.id | Should -Be 'ok'
            $script:Sleeps | Should -Be @(4, 8)
            Should -Invoke Write-Log -Times 2 -Exactly -ParameterFilter { $Level -eq 'WARN' -and $Message -like 'Graph-Drosselung erkannt. Erneuter Versuch in * Sekunden (*/6).' }
        }

        It 'retries the error that a freshly created group does not exist yet' {
            $groupError = [pscustomobject]@{
                error = [pscustomobject]@{ code = 'Request_BadRequest'; message = 'Group 11111111-2222-3333-4444-555555555555 does not exist' }
            }
            $script:Responses = @(
                New-TestResult -StatusCode 400 -Body $groupError
                New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'ok' })
            )

            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
                Invoke-Graph -Method POST -Uri 'https://graph.microsoft.com/v1.0/x' -Body @{ a = 1 }
            }

            $result.id | Should -Be 'ok'
            Should -Invoke Invoke-AzureApiRequest -Times 2 -Exactly
        }

        It 'retries HTTP 404 on reads of invitations and requests (propagation)' -ForEach @(
            @{ Uri = 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceInvitations/i1' }
            @{ Uri = 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRequests/r1' }
        ) {
            $script:Responses = @(
                New-TestResult -StatusCode 404
                New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'ok' })
            )
            $script:ReadUri = $Uri

            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri $script:ReadUri }

            $result.id | Should -Be 'ok'
            Should -Invoke Invoke-AzureApiRequest -Times 2 -Exactly
        }

        It 'does not retry HTTP 404 on other reads or on writes' -ForEach @(
            @{ Method = 'GET'; Uri = 'https://graph.microsoft.com/v1.0/me' }
            @{ Method = 'GET'; Uri = 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRelationships/x' }
            @{ Method = 'POST'; Uri = 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceInvitations' }
        ) {
            $script:Responses = @(New-TestResult -StatusCode 404)
            $script:Case = $_

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method $script:Case.Method -Uri $script:Case.Uri -Body @{ a = 1 }
                }
            } | Should -Throw -ExpectedMessage '*404*'

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
            $script:Sleeps.Count | Should -Be 0
        }

        It 'does not retry a plain HTTP 403' {
            $script:Responses = @(New-TestResult -StatusCode 403 -Body ([pscustomobject]@{ error = [pscustomobject]@{ code = 'Forbidden'; message = 'Insufficient directory role' } }))

            $record = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri $script:InvitationsUri }
            }
            catch {
                $record = $_
            }

            Get-GraphErrorText -ErrorRecord $record | Should -Match '403.*Insufficient directory role'
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
            $script:Sleeps.Count | Should -Be 0
        }

        It 'retries HTTP 403 exactly once after a role activation of the session' {
            $script:Session.ForbiddenRetryRemaining = 1
            $script:Responses = @(New-TestResult -StatusCode 403)

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri $script:InvitationsUri }
            } | Should -Throw -ExpectedMessage '*403*'

            Should -Invoke Invoke-AzureApiRequest -Times 2 -Exactly
            $script:Sleeps | Should -Be @(4)
            $script:Session.ForbiddenRetryRemaining | Should -Be 0
        }

        It 'continues normally when the single retry after an activation succeeds' {
            $script:Session.ForbiddenRetryRemaining = 1
            $script:Responses = @(
                New-TestResult -StatusCode 403
                New-TestResult -StatusCode 200 -Body ([pscustomobject]@{ id = 'ok' })
            )

            $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri $script:InvitationsUri }

            $result.id | Should -Be 'ok'
            $script:Session.ForbiddenRetryRemaining | Should -Be 0
        }

        It 'does not use the 403 retry for calls outside of tenantGovernance' {
            $script:Session.ForbiddenRetryRemaining = 1
            $script:Responses = @(New-TestResult -StatusCode 403)

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignmentScheduleInstances'
                }
            } | Should -Throw -ExpectedMessage '*403*'

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
            $script:Session.ForbiddenRetryRemaining | Should -Be 1
        }
    }

    Context 'failures' {
        It 'fails without a retry loop when the circuit breaker of the engine is open' {
            $script:Responses = @(New-TestResult -StatusCode 0 -ErrorText "Circuit breaker is open for [$script:MasterId] / Graph.")

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri $script:InvitationsUri }
            } | Should -Throw -ExpectedMessage "*Schutzschalter*master.example.com*kein erneuter Versuch*"

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
            $script:Sleeps.Count | Should -Be 0
        }

        It 'fails without a retry when Graph cannot be reached' {
            $script:Responses = @(New-TestResult -StatusCode 0 -ErrorText 'No such host is known.')

            {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me' }
            } | Should -Throw -ExpectedMessage '*nicht erreichbar*No such host is known.*'

            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
        }

        It 'reports a timeout of the engine call' {
            Mock Invoke-AzureApiRequest { throw 'The operation was canceled.' }

            $caught = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/me' }
            }
            catch {
                $caught = $_
            }

            $caught | Should -Not -BeNullOrEmpty
            $caught.Exception.Message | Should -Be 'The operation was canceled.'
            $caught.Exception.Data['GovernanceFriendlyMessage'] |
                Should -Match 'nicht abgeschlossen.*60 Sekunden'
        }

        It 'raises an error record with status, code, message and request ID' {
            $script:Responses = @(
                New-TestResult -StatusCode 403 -Headers @{
                    'request-id'        = 'abc-123'
                    'client-request-id' = 'client-456'
                } -Body (
                    [pscustomobject]@{ error = [pscustomobject]@{ code = 'Authorization_RequestDenied'; message = 'Insufficient privileges' } }
                )
            )

            $record = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x' }
            }
            catch {
                $record = $_
            }

            $record | Should -BeOfType ([System.Management.Automation.ErrorRecord])
            Test-GraphForbidden -ErrorRecord $record | Should -BeTrue
            $info = Get-GraphErrorInfo -Value $record
            $info.Code | Should -Be 'Authorization_RequestDenied'
            $info.Message | Should -Be 'Insufficient privileges (request-id: abc-123)'
            $record.Exception.Data['GraphRequestId'] | Should -BeExactly 'abc-123'
            $record.Exception.Data['GraphClientRequestId'] | Should -BeExactly 'client-456'
            $correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $record
            $correlation.RequestId | Should -BeExactly 'abc-123'
            $correlation.ClientRequestId | Should -BeExactly 'client-456'
        }

        It 'does not retain malformed or secret-like diagnostic headers' {
            $script:Responses = @(
                New-TestResult -StatusCode 500 -Headers @{
                    'request-id'        = 'eyJheader.payload.signature'
                    'client-request-id' = 'Bearer sensitive-value'
                } -Body (
                    [pscustomobject]@{ error = [pscustomobject]@{ code = 'InternalError'; message = 'Server error' } }
                )
            )
            $record = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x'
                }
            }
            catch {
                $record = $_
            }

            $record.Exception.Data.Contains('GraphRequestId') | Should -BeFalse
            $record.Exception.Data.Contains('GraphClientRequestId') | Should -BeFalse
            (Get-GraphErrorText -ErrorRecord $record) | Should -Not -Match 'sensitive-value|eyJheader'
        }

        It 'keeps PIM policy errors readable for the PIM helpers' {
            $policyError = [pscustomobject]@{
                error = [pscustomobject]@{ code = 'RoleAssignmentRequestPolicyValidationFailed'; message = 'ExpirationRule: The maximum allowed duration is exceeded.' }
            }
            $script:Responses = @(New-TestResult -StatusCode 400 -Body $policyError)

            $record = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock {
                    Invoke-Graph -Method POST -Uri $script:RoleAssignmentRequestsEndpoint -Body @{ action = 'selfActivate' }
                }
            }
            catch {
                $record = $_
            }

            $roleEntry = [pscustomobject]@{ RoleName = 'Global Administrator' }

            Get-PimFailureMessage -ErrorRecord $record -RoleEntry $roleEntry -DurationMinutes 480 |
                Should -Match "ExpirationRule.*'Global Administrator'|'Global Administrator'.*ExpirationRule"
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly
        }

        It 'records the HTTP status code on the error for callers that must not parse text' {
            $script:Responses = @(New-TestResult -StatusCode 403 -Body ([pscustomobject]@{ error = [pscustomobject]@{ code = 'Forbidden'; message = 'Nein' } }))

            $record = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x' }
            }
            catch {
                $record = $_
            }

            Get-GraphStatusCode -ErrorRecord $record | Should -Be 403
        }

        It 'reports status code 0 for an error without an HTTP response' {
            $record = $null

            try {
                throw 'kein HTTP'
            }
            catch {
                $record = $_
            }

            Get-GraphStatusCode -ErrorRecord $record | Should -Be 0
        }

        It 'does not let a token appear in the error text' {
            $script:Jwt = New-TestAccessToken -Claims @{ tid = $script:MasterId }
            $script:Responses = @(New-TestResult -StatusCode 401 -Body ([pscustomobject]@{ error = [pscustomobject]@{ code = 'InvalidAuthenticationToken'; message = "Token $script:Jwt abgelehnt, Bearer $script:Jwt" } }))

            $record = $null

            try {
                Use-GovernanceSession -Session $script:Session -ScriptBlock { Invoke-Graph -Method GET -Uri 'https://graph.microsoft.com/v1.0/x' }
            }
            catch {
                $record = $_
            }

            Get-GraphErrorText -ErrorRecord $record | Should -Not -Match ([regex]::Escape($script:Jwt))
        }
    }
}

Describe 'Write-Log' {
    BeforeEach {
        $script:LogDirectory = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('log-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:LogDirectory
        $script:LogFile = Join-Path -Path $script:LogDirectory -ChildPath 'handshake.log'
    }

    AfterEach {
        $script:LogFilePath = $null
        Remove-Item -LiteralPath $script:LogDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'writes UTF-8 without BOM, a UTC timestamp and no token' {
        $jwt = New-TestAccessToken -Claims @{ tid = $script:MemberId }
        Initialize-LogFile -RequestedPath $script:LogFile

        Write-Log -Message "Größe prüfen Bearer $jwt und $jwt" 6>$null
        Write-Log -Level WARN -Message 'Warnung' 3>$null 6>$null

        $bytes = [System.IO.File]::ReadAllBytes($script:LogFile)
        ($bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) | Should -BeFalse

        $content = [System.Text.Encoding]::UTF8.GetString($bytes)
        $content | Should -Match 'Größe prüfen'
        $content | Should -Not -Match ([regex]::Escape($jwt))
        $content | Should -Match '<redacted'

        $lines = @($content -split '\r?\n' | Where-Object { $_ })
        $lines.Count | Should -Be 2
        $lines[0] | Should -Match '^\[\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d+Z\] \[INFO\] '
        $lines[1] | Should -Match '\[WARN\] Warnung$'
    }

    It 'writes the file under -WhatIf' {
        Initialize-LogFile -RequestedPath $script:LogFile
        $WhatIfPreference = $true

        try {
            Write-Log -Message 'Trockenlauf' 6>$null
        }
        finally {
            $WhatIfPreference = $false
        }

        (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match 'Trockenlauf'
    }

    It 'reports a write failure and goes on' {
        $script:LogFilePath = Join-Path -Path $script:LogDirectory -ChildPath 'fehlt\handshake.log'

        { Write-Log -Message 'Weiter' 6>$null 3>$null } | Should -Not -Throw
    }

    It 'requires an existing directory for the log file' {
        { Initialize-LogFile -RequestedPath (Join-Path -Path $script:LogDirectory -ChildPath 'fehlt\x.log') } |
            Should -Throw -ExpectedMessage '*Verzeichnis für die Logdatei existiert nicht*'
    }
}

Describe 'Get-ConsoleStyle' {
    BeforeAll {
        # Alle Eingaben der Erkennung sind Parameter; ohne Angabe läse sie die Werte der laufenden Sitzung.
        function Get-StyleFor {
            param([hashtable] $Override = @{})

            $parameters = @{
                OutputRedirected = $false
                NoColor          = ''
                Term             = 'xterm-256color'
                HostName         = 'ConsoleHost'
                WindowsHost      = $true
                Encoding         = [System.Text.Encoding]::UTF8
            }

            foreach ($key in $Override.Keys) {
                $parameters[$key] = $Override[$key]
            }

            return Get-ConsoleStyle @parameters
        }
    }

    It 'shows symbols, frames and colors in a normal console' {
        $style = Get-StyleFor

        $style.Color | Should -BeTrue
        $style.Unicode | Should -BeTrue
        $style.Reason | Should -Be ''
    }

    It 'falls back to ASCII without colors when <Name>' -ForEach @(
        @{ Name = 'the output of the console is redirected'; Override = @{ OutputRedirected = $true }; Reason = '*umgeleitet*' }
        @{ Name = 'NO_COLOR is set'; Override = @{ NoColor = '1' }; Reason = '*NO_COLOR*' }
        @{ Name = 'TERM is dumb'; Override = @{ Term = 'dumb' }; Reason = '*dumb*' }
    ) {
        $style = Get-StyleFor -Override $Override

        $style.Color | Should -BeFalse
        $style.Unicode | Should -BeFalse
        $style.Reason | Should -BeLike $Reason
    }

    It 'ignores an empty NO_COLOR, as no-color.org asks' {
        $style = Get-StyleFor -Override @{ NoColor = '' }

        $style.Color | Should -BeTrue
        $style.Unicode | Should -BeTrue
    }

    It 'does not trust the redirection flag of the Visual Studio Code host, which redirects its own output' {
        $style = Get-StyleFor -Override @{ HostName = 'Visual Studio Code Host'; OutputRedirected = $true }

        $style.Color | Should -BeTrue
        $style.Unicode | Should -BeTrue
    }

    It 'keeps the colors but uses the ASCII symbols on a host that is not known to show the characters' {
        $style = Get-StyleFor -Override @{ HostName = 'ServerRemoteHost' }

        $style.Color | Should -BeTrue
        $style.Unicode | Should -BeFalse
        $style.Reason | Should -BeLike "*'ServerRemoteHost'*"
    }

    It 'uses ASCII on Linux and macOS when the output encoding cannot map the characters' {
        $style = Get-StyleFor -Override @{ WindowsHost = $false; Encoding = [System.Text.Encoding]::ASCII }

        $style.Color | Should -BeTrue
        $style.Unicode | Should -BeFalse
        $style.Reason | Should -BeLike '*Ausgabekodierung*'
    }

    It 'shows Unicode on Linux and macOS with a UTF-8 output encoding' {
        (Get-StyleFor -Override @{ WindowsHost = $false; Encoding = [System.Text.Encoding]::UTF8 }).Unicode | Should -BeTrue
    }

    It 'shows Unicode on Windows whatever the code page, because the console writes UTF-16' {
        (Get-StyleFor -Override @{ WindowsHost = $true; Encoding = [System.Text.Encoding]::ASCII }).Unicode | Should -BeTrue
    }

    It 'reads NO_COLOR from the environment when the value is not given' {
        $previous = $env:NO_COLOR

        try {
            $env:NO_COLOR = '1'
            $style = Get-ConsoleStyle -OutputRedirected $false -Term 'xterm' -HostName 'ConsoleHost' -WindowsHost $true -Encoding ([System.Text.Encoding]::UTF8)
        }
        finally {
            if ($null -eq $previous) {
                Remove-Item -Path Env:\NO_COLOR -ErrorAction SilentlyContinue
            }
            else {
                $env:NO_COLOR = $previous
            }
        }

        $style.Color | Should -BeFalse
        $style.Unicode | Should -BeFalse
    }

    It 'answers for the running session without arguments' {
        $style = Get-ConsoleStyle

        @($style.PSObject.Properties.Name) | Should -Be @('Color', 'Unicode', 'Reason')
        ($style.Unicode -and -not $style.Color) | Should -BeFalse
    }
}

Describe 'Console output' {
    BeforeAll {
        $script:UnicodeStyle = [pscustomobject]@{ Color = $true; Unicode = $true; Reason = '' }
        $script:AsciiStyle = [pscustomobject]@{ Color = $false; Unicode = $false; Reason = 'NO_COLOR ist gesetzt' }
        $script:Dot = [string] [char] 0x00B7
        $script:BoxTop = [string] [char] 0x250C
        $script:BoxBottom = [string] [char] 0x2514
        $script:BoxLine = [string] [char] 0x2500
        $script:BoxSide = [string] [char] 0x2502
        $script:BannerStart = [string] [char] 0x2554
        $script:BannerLine = [string] [char] 0x2550

        # Fügt die Aufrufe von Write-Host zu Zeilen zusammen: Teilstücke mit -NoNewline gehören zur selben Zeile, und
        # Zeilenumbrüche im Text (Leerzeile vor einem Banner, Zeilen eines Rahmens) trennen weitere Zeilen.
        function Get-HostLine {
            $lines = [System.Collections.Generic.List[string]]::new()
            $current = [System.Text.StringBuilder]::new()

            foreach ($call in $script:HostCalls) {
                [void] $current.Append($call.Text)

                if (-not $call.NoNewline) {
                    foreach ($part in ($current.ToString() -split '\r?\n')) {
                        $lines.Add($part)
                    }

                    [void] $current.Clear()
                }
            }

            return $lines.ToArray()
        }

        function New-BoxAssignment {
            param(
                [string] $GroupDisplayName = '',
                [string] $GroupId = '',
                [string] $NestedName = '',
                [string[]] $Role = @('Rolle 1')
            )

            $assignment = [ordered]@{}

            if ($GroupDisplayName) {
                $assignment.groupDisplayName = $GroupDisplayName
            }

            $group = [ordered]@{}

            if ($GroupId) {
                $group.id = $GroupId
            }

            if ($NestedName) {
                $group.displayName = $NestedName
            }

            if ($group.Count -gt 0) {
                $assignment.group = [pscustomobject] $group
            }

            $assignment.roleTemplates = @($Role | ForEach-Object { [pscustomobject]@{ id = "id-$_"; name = $_ } })

            return [pscustomobject] $assignment
        }

        function New-BoxRequest {
            param([object[]] $Assignment, [switch] $NoApplication)

            $applications = @(if ($NoApplication) { } else { [pscustomobject]@{ displayName = 'App 1'; appId = 'app-1' } })
            $snapshot = [pscustomobject]@{
                delegatedAdministrationRoleAssignments = @($Assignment)
                multiTenantApplicationsToProvision     = $applications
            }

            return [pscustomobject]@{
                Id               = 'req-1'
                Version          = 3
                RoleCount        = @($Assignment).Count
                ApplicationCount = $applications.Count
                Snapshot         = $snapshot
            }
        }

        function Get-BoxTemplate {
            return [pscustomobject]@{ DisplayName = 'Bnk-Tier0-01' }
        }
    }

    BeforeEach {
        $script:TestStyle = $script:UnicodeStyle
        $script:HostCalls = [System.Collections.Generic.List[object]]::new()
        $script:ConsoleIndent = 0
        $script:DiagnosticOutput = $false
        $script:BetaNoticeShown = $false
        $script:SignInTotals = @{ Master = 0; Member = 0 }
        $script:LogFilePath = $null
        $script:LogDirectory = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('console-' + [guid]::NewGuid().ToString('N'))
        $null = New-Item -ItemType Directory -Path $script:LogDirectory
        $script:LogFile = Join-Path -Path $script:LogDirectory -ChildPath 'handshake.log'
        Mock Get-ConsoleStyle { $script:TestStyle }
        Mock Write-Host {
            $script:HostCalls.Add([pscustomobject]@{
                    Text       = [string] $Object
                    Color      = [string] $ForegroundColor
                    Background = [string] $BackgroundColor
                    NoNewline  = [bool] $NoNewline
                })
        }
    }

    AfterEach {
        $script:LogFilePath = $null
        $script:ConsoleIndent = 0
        $script:DiagnosticOutput = $false
        $script:BetaNoticeShown = $false
        $script:SignInTotals = @{ Master = 0; Member = 0 }
        Remove-Item -LiteralPath $script:LogDirectory -Recurse -Force -ErrorAction SilentlyContinue
    }

    Context 'status symbols' {
        It 'maps <Name> to the level <Level>, the symbol and the ASCII fallback' -ForEach @(
            @{ Name = 'Done'; Level = 'INFO'; Code = 0x2714; Ascii = '[OK]' }
            @{ Name = 'Failed'; Level = 'ERROR'; Code = 0x2716; Ascii = '[FEHLER]' }
            @{ Name = 'Warning'; Level = 'WARN'; Code = 0x25B2; Ascii = '[WARN]' }
            @{ Name = 'Info'; Level = 'INFO'; Code = 0x25CF; Ascii = '[INFO]' }
            @{ Name = 'Action'; Level = 'INFO'; Code = 0x2192; Ascii = '[>]' }
            @{ Name = 'Wait'; Level = 'INFO'; Code = 0x003F; Ascii = '[?]' }
        ) {
            $entry = $script:StatusSymbols[$Name]

            $entry.Level | Should -Be $Level
            $entry.Unicode | Should -Be ([string] [char] $Code)
            $entry.Ascii | Should -BeExactly $Ascii
        }

        It 'shows <Name> with its symbol and writes level <Level> to the log file' -ForEach @(
            @{ Name = 'Done'; Level = 'INFO'; Code = 0x2714 }
            @{ Name = 'Failed'; Level = 'ERROR'; Code = 0x2716 }
            @{ Name = 'Warning'; Level = 'WARN'; Code = 0x25B2 }
            @{ Name = 'Info'; Level = 'INFO'; Code = 0x25CF }
            @{ Name = 'Action'; Level = 'INFO'; Code = 0x2192 }
            @{ Name = 'Wait'; Level = 'INFO'; Code = 0x003F }
        ) {
            Initialize-LogFile -RequestedPath $script:LogFile

            Write-Log -Symbol $Name -Message 'Text'

            @(Get-HostLine)[-1] | Should -Be ('  ' + [char] $Code + ' Text')
            @(Get-Content -LiteralPath $script:LogFile)[-1] | Should -Match "^\[[^\]]+\] \[$Level\] Text$"
        }

        It 'shows the ASCII tag of <Name> in columns of the same width, without any color' -ForEach @(
            @{ Name = 'Done'; Ascii = '[OK]' }
            @{ Name = 'Failed'; Ascii = '[FEHLER]' }
            @{ Name = 'Warning'; Ascii = '[WARN]' }
            @{ Name = 'Info'; Ascii = '[INFO]' }
            @{ Name = 'Action'; Ascii = '[>]' }
            @{ Name = 'Wait'; Ascii = '[?]' }
        ) {
            $script:TestStyle = $script:AsciiStyle

            Write-Log -Symbol $Name -Message 'Text'

            @(Get-HostLine)[-1] | Should -BeExactly ('  ' + $Ascii.PadRight(8) + ' Text')
            @($script:HostCalls | Where-Object { $_.Color -or $_.Background }).Count | Should -Be 0
        }

        It 'shows the symbol of the level when only the level is given: WARN yellow, ERROR red, INFO none' {
            Write-Log -Level WARN -Message 'W'
            Write-Log -Level ERROR -Message 'E'
            Write-Log -Message 'I'

            $lines = @(Get-HostLine)
            $lines[0] | Should -Be ('  ' + [char] 0x25B2 + ' W')
            $lines[1] | Should -Be ('  ' + [char] 0x2716 + ' E')
            $lines[2] | Should -Be '    I'
            @($script:HostCalls | Where-Object { $_.Text -eq 'W' })[0].Color | Should -Be 'Yellow'
            @($script:HostCalls | Where-Object { $_.Text -eq 'E' })[0].Color | Should -Be 'Red'
            @($script:HostCalls | Where-Object { $_.Text -eq 'I' })[0].Color | Should -BeNullOrEmpty
        }

        It 'takes the level of the log file from the level when both are given' {
            Initialize-LogFile -RequestedPath $script:LogFile

            Write-Log -Level INFO -Symbol Warning -Message 'Hinweis'

            @(Get-Content -LiteralPath $script:LogFile)[-1] | Should -Match '\[INFO\] Hinweis$'
            @(Get-HostLine)[-1] | Should -Be ('  ' + [char] 0x25B2 + ' Hinweis')
        }

        It 'no longer writes a warning to the warning stream of PowerShell' {
            $output = Write-Log -Level WARN -Message 'Hinweis' 3>&1

            @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 0
            @(Get-HostLine)[-1] | Should -BeLike '*Hinweis'
        }
    }

    Context 'indent, counter, details and highlight' {
        It 'indents by level: 0 for the Master, 1 for a Member, 2 for a template' -ForEach @(
            @{ Indent = 0; Expected = '  ' + [char] 0x25CF + ' x' }
            @{ Indent = 1; Expected = '    ' + [char] 0x25CF + ' x' }
            @{ Indent = 2; Expected = '      ' + [char] 0x25CF + ' x' }
        ) {
            Write-Log -Symbol Info -Indent $Indent -Message 'x'

            @(Get-HostLine)[-1] | Should -Be $Expected
        }

        It 'indents the ASCII lines by the same levels, behind a column of eight characters' {
            $script:TestStyle = $script:AsciiStyle

            Write-Log -Symbol Info -Indent 2 -Message 'x'

            @(Get-HostLine)[-1] | Should -Be ('      ' + '[INFO]'.PadRight(8) + ' x')
        }

        It 'takes the indent of the running section when none is given' {
            Write-Phase -Title 'MEMBER 1 von 1' -Kind Member

            Write-Log -Symbol Info -Message 'x'

            $script:ConsoleIndent | Should -Be 1
            @(Get-HostLine)[-1] | Should -Be ('    ' + [char] 0x25CF + ' x')
        }

        It 'puts the counter before the text on the console only' {
            Initialize-LogFile -RequestedPath $script:LogFile

            Write-Log -Symbol Action -Indent 2 -Counter 'Template 1 von 3' -Message 'Lege den Request an.'

            @(Get-HostLine)[-1] | Should -Be ('      ' + [char] 0x2192 + ' Template 1 von 3 ' + $script:Dot + ' Lege den Request an.')
            @(Get-Content -LiteralPath $script:LogFile)[-1] | Should -Match '\[INFO\] Lege den Request an\.$'
        }

        It 'keeps a detail line out of the console but writes it to the log file' {
            Initialize-LogFile -RequestedPath $script:LogFile

            Write-Log -Detail -Message 'Einzelheit'

            $script:HostCalls.Count | Should -Be 0
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match '\[INFO\] Einzelheit'
        }

        It 'shows a detail line dimmed with -Diagnostic' {
            $script:DiagnosticOutput = $true

            Write-Log -Detail -Message 'Einzelheit'

            @(Get-HostLine)[-1] | Should -BeLike '*Einzelheit'
            @($script:HostCalls | Where-Object { $_.Text -eq 'Einzelheit' })[0].Color | Should -Be 'DarkGray'
        }

        It 'highlights a line black on yellow' {
            Write-Log -Symbol Wait -Highlight -Message 'Anmeldung'

            $highlighted = @($script:HostCalls | Where-Object { $_.Background -eq 'Yellow' })
            $highlighted.Count | Should -BeGreaterThan 1
            @($highlighted | Where-Object { $_.Text.Trim() -and $_.Color -ne 'Black' }).Count | Should -Be 0
        }

        It 'keeps a token out of the console, out of a prebuilt line and out of the log file' {
            $jwt = New-TestAccessToken -Claims @{ tid = $script:MemberId }
            Initialize-LogFile -RequestedPath $script:LogFile

            Write-Log -Message "Bearer $jwt und $jwt"
            Write-Log -Message 'Tabelle' -ConsoleLine @(New-ConsoleSegment -Text "Zeile mit $jwt")

            $console = (Get-HostLine) -join "`n"
            $console | Should -Not -Match ([regex]::Escape($jwt))
            $console | Should -Match '<redacted'
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Not -Match ([regex]::Escape($jwt))
        }
    }

    Context 'banners' {
        It 'prints a boxed phase banner of the same width after an empty line and writes the plain line to the log file' {
            Initialize-LogFile -RequestedPath $script:LogFile

            Write-Phase -Title ('PHASE 1 ' + $script:Dot + ' MASTER')

            $lines = @(Get-HostLine)
            $lines[0] | Should -Be ''
            $lines[1] | Should -BeLike ($script:BannerStart + $script:BannerLine + $script:BannerLine + ' PHASE 1 ' + $script:Dot + ' MASTER ' + $script:BannerLine + '*')
            $lines[1].Length | Should -Be 60
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match ('\[INFO\] === PHASE 1 ' + $script:Dot + ' MASTER ===')
        }

        It 'prints the ASCII banner when the host shows no Unicode' {
            $script:TestStyle = $script:AsciiStyle

            Write-Phase -Title 'ZUSAMMENFASSUNG'

            $lines = @(Get-HostLine)
            $lines[1] | Should -BeLike '+== ZUSAMMENFASSUNG =*'
            $lines[1].Length | Should -Be 60
            @($script:HostCalls | Where-Object { $_.Color }).Count | Should -Be 0
        }

        It 'sets the indent: Member 1, Phase 0, and leaves it alone for a step' {
            Write-Phase -Title 'MEMBER 1 von 2' -Kind Member
            $script:ConsoleIndent | Should -Be 1

            Write-Phase -Title 'ABGLEICH' -Kind Step
            $script:ConsoleIndent | Should -Be 1

            Write-Phase -Title 'ZUSAMMENFASSUNG'
            $script:ConsoleIndent | Should -Be 0
        }

        It 'prints a step in the indent of the section, with a lighter banner and a plain line of its own in the log file' {
            Initialize-LogFile -RequestedPath $script:LogFile
            Write-Phase -Title 'MEMBER 1 von 2' -Kind Member
            $script:HostCalls.Clear()

            Write-Phase -Title 'ABGLEICH' -Kind Step

            $lines = @(Get-HostLine)
            $lines.Count | Should -Be 1
            $lines[0] | Should -BeLike ('    ' + $script:BannerStart + $script:BannerLine + ' ABGLEICH ' + $script:BannerLine + '*')
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match '\[INFO\] --- ABGLEICH ---'
        }
    }

    Context 'notice before a sign-in' {
        It 'names tenant and account type of the Master and the hint about the window, in one highlighted line' {
            Write-SignInNotice -Session (New-TestSession -Kind Master)

            $lines = @(Get-HostLine)
            $lines.Count | Should -Be 1
            $lines[0] | Should -Be ('  ? Anmeldung am Master master.example.com: Bitte das Konto des Master-Tenants wählen. Das Anmeldefenster kann hinter anderen Fenstern liegen.')
            @($script:HostCalls | Where-Object { $_.Background -eq 'Yellow' }).Count | Should -BeGreaterThan 1
        }

        It 'offers an account of the Member or a Master account (delegation) for the Member' {
            Write-SignInNotice -Session (New-TestSession -Kind Member)

            @(Get-HostLine)[-1] | Should -Be '  ? Anmeldung am Member member.example.com: Bitte ein für diesen Member autorisiertes Konto auswählen. Zulässig sind ein lokales Member-Konto oder ein autorisiertes Master/GDAP-Konto. Ein Konto eines anderen Members wird nicht automatisch übernommen; die Kontoauswahl wird für diesen neuen Tenant explizit geöffnet. Das Anmeldefenster kann hinter anderen Fenstern liegen.'
        }

        It 'asks for the same account on the second sign-in and names the reason' {
            $session = New-TestSession -Kind Member
            $session.Account = 'admin@member.example.com'

            Write-SignInNotice -Session $session -Second -Reason 'Das gehaltene Token enthält die Rolle noch nicht (Claim wids).'

            @(Get-HostLine)[-1] | Should -Be "  ? Zweite Anmeldung am Member member.example.com: Das gehaltene Token enthält die Rolle noch nicht (Claim wids). Bitte dasselbe Konto wie zuvor wählen ('admin@member.example.com'). Das Anmeldefenster kann hinter anderen Fenstern liegen."
        }

        It 'names only the account reused for the same canonical Member tenant' {
            $session = New-TestSession -Kind Member
            $session.AuthenticationContextState = 'Reused'
            $session.LoginHint = 'admin@member.example.com'

            Write-SignInNotice -Session $session

            @(Get-HostLine)[-1] | Should -Be '  ? Anmeldung am Member member.example.com: Für genau diesen Tenant ist ''admin@member.example.com'' bekannt. Ein lokales Member-Konto oder ein autorisiertes Master/GDAP-Konto ist zulässig; das Konto bleibt tenantgebunden. Das Anmeldefenster kann hinter anderen Fenstern liegen.'
        }

        It 'prints the notice with the ASCII tag and without color when the host shows no Unicode' {
            $script:TestStyle = $script:AsciiStyle

            Write-SignInNotice -Session (New-TestSession -Kind Master)

            @(Get-HostLine)[-1] | Should -BeLike '  [[]?]      Anmeldung am Master master.example.com:*'
            @($script:HostCalls | Where-Object { $_.Color -or $_.Background }).Count | Should -Be 0
        }
    }

    Context 'snapshot box' {
        It 'shows template and version, each group with its roles, the applications and the effect in a frame' {
            $request = New-BoxRequest -Assignment @(
                New-BoxAssignment -GroupDisplayName 'GDAP-Bnk-Admins' -GroupId 'g1' -Role @('Global Administrator', 'Cloud Application Administrator')
                New-BoxAssignment -GroupDisplayName 'GDAP-Bnk-Reader' -GroupId 'g2' -Role @('Security Reader')
            )

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate) -Counter 'Template 1 von 2'

            $lines = @(Get-HostLine)
            $lines.Count | Should -Be 7
            $lines[0].TrimStart() | Should -BeLike ($script:BoxTop + $script:BoxLine + ' Annahme ' + $script:Dot + ' Template 1 von 2 ' + $script:BoxLine + '*')
            $lines[1] | Should -Match ($script:BoxSide + ' Template\s+Bnk-Tier0-01 ' + $script:Dot + ' Version 3$')
            $lines[2] | Should -Match ($script:BoxSide + ' Rolle\s+Global Administrator, Cloud Application Administrator ' + $script:Dot + ' Gruppe GDAP-Bnk-Admins$')
            $lines[3] | Should -Match ($script:BoxSide + ' Rolle\s+Security Reader ' + $script:Dot + ' Gruppe GDAP-Bnk-Reader$')
            $lines[4] | Should -Match ($script:BoxSide + ' Anwendung App 1 \(app-1\)$')
            $lines[5] | Should -Match ($script:BoxSide + ' Wirkung\s+Die Annahme gewährt dem Master diese Rollen im Member-Tenant member\.example\.com\.$')
            $lines[6].TrimStart() | Should -Match ('^' + $script:BoxBottom + $script:BoxLine + '+$')
        }

        It 'names the group by <Case>, never with an empty name' -ForEach @(
            @{ Case = 'groupDisplayName'; Assignment = @{ GroupDisplayName = 'GDAP-Bnk-Admins'; GroupId = 'g1'; NestedName = 'Verschachtelt' }; Expected = 'Gruppe GDAP-Bnk-Admins' }
            @{ Case = 'group.displayName'; Assignment = @{ GroupId = 'g1'; NestedName = 'Verschachtelt' }; Expected = 'Gruppe Verschachtelt' }
            @{ Case = 'the group ID'; Assignment = @{ GroupId = 'g1' }; Expected = 'Gruppe g1' }
            @{ Case = 'unknown'; Assignment = @{}; Expected = 'Gruppe (unbekannt)' }
        ) {
            $request = New-BoxRequest -Assignment @(New-BoxAssignment @Assignment -Role @('Rolle 1'))

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            $role = @(@(Get-HostLine) | Where-Object { $_ -match ($script:BoxSide + ' Rolle ') })
            $role.Count | Should -Be 1
            $role[0] | Should -Match ('Rolle 1 ' + $script:Dot + ' ' + [regex]::Escape($Expected) + '$')
            ((Get-HostLine) -join "`n") | Should -Not -Match 'Gruppe\s*:'
        }

        It 'says in the frame that no role is granted when the template names none' {
            $request = New-BoxRequest -Assignment @() -NoApplication

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            ((Get-HostLine) -join "`n") | Should -Match 'Das Template nennt keine Rolle; die Annahme gewährt dem Master keine Rolle im Member-Tenant member\.example\.com\.'
        }

        It 'draws the frame with + - | when the host shows no Unicode' {
            $script:TestStyle = $script:AsciiStyle
            $request = New-BoxRequest -Assignment @(New-BoxAssignment -GroupDisplayName 'GDAP-Bnk-Admins' -GroupId 'g1')

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            $lines = @(Get-HostLine)
            $lines[0].TrimStart() | Should -BeLike '+- Annahme -*'
            $lines[1] | Should -Match '^\s+\| Template\s+Bnk-Tier0-01 '
            $lines[-1].TrimStart() | Should -Match '^\+-+$'
            ($lines -join '') | Should -Not -Match '[^\u0000-\u00FF]'
        }

        It 'colors the line about the effect yellow' {
            $request = New-BoxRequest -Assignment @(New-BoxAssignment -GroupDisplayName 'GDAP-Bnk-Admins' -GroupId 'g1')

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            @($script:HostCalls | Where-Object { $_.Text -like 'Die Annahme gewährt dem Master*' })[0].Color | Should -Be 'Yellow'
        }

        It 'keeps the plain lines of the snapshot for the log file and shows them on the console only with -Diagnostic' {
            Initialize-LogFile -RequestedPath $script:LogFile
            $request = New-BoxRequest -Assignment @(New-BoxAssignment -GroupDisplayName 'GDAP-Bnk-Admins' -GroupId 'g1' -Role @('Rolle 1'))

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $log | Should -Match "\[INFO\] Snapshot des Requests req-1 für member\.example\.com: Template 'Bnk-Tier0-01' \(Version 3\), Rollenzuweisungen: 1, Anwendungen: 1\."
            $log | Should -Match '\[INFO\]   Rollenzuweisung: Gruppe GDAP-Bnk-Admins \(g1\): Rolle 1'
            $log | Should -Match '\[INFO\]   Anwendung: App 1 \(app-1\)'
            ((Get-HostLine) -join "`n") | Should -Not -Match 'Rollenzuweisung:'

            $script:HostCalls.Clear()
            $script:DiagnosticOutput = $true

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            ((Get-HostLine) -join "`n") | Should -Match 'Rollenzuweisung: Gruppe GDAP-Bnk-Admins \(g1\): Rolle 1'
        }

        It 'names the group in the plain line of the log file as well, never as an empty "Gruppe :"' {
            Initialize-LogFile -RequestedPath $script:LogFile
            $request = New-BoxRequest -Assignment @(New-BoxAssignment -Role @('Rolle 1'))

            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate)

            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $log | Should -Match 'Rollenzuweisung: Gruppe \(unbekannt\): Rolle 1'
            $log | Should -Not -Match 'Gruppe\s*:'
        }
    }

    Context 'summary' {
        BeforeEach {
            $script:Results = @(
                New-MemberResult -Member 'member1.example.com' -Status 'Ready' -Created 1 -Renewed 1 -Orphans 1 -Duration ([timespan]::FromSeconds(62))
                New-MemberResult -Member 'm2.example.com' -Status 'Failed' -Message 'Fehler' -Duration ([timespan]::FromSeconds(5))
            )
        }

        It 'prints a table with a row per Member and the number of sign-ins' {
            $script:SignInTotals = @{ Master = 2; Member = 3 }

            Write-RunSummary -Result $script:Results

            $lines = @(Get-HostLine)
            $lines.Count | Should -Be 5
            $lines[0] | Should -Match '^\s+Member\s+Status\s+Created\s+Renewed\s+Current\s+Orphans\s+Terminated\s+TerminationSkipped\s+Abgelehnt\s+Dauer\s*$'
            $lines[1] | Should -Match ('^\s+' + $script:BoxLine + '+ ' + $script:BoxLine + '+ ')
            $lines[2] | Should -Match '^\s+member1\.example\.com\s+Ready\s+1\s+1\s+0\s+1\s+0\s+0\s+0\s+00:01:02$'
            $lines[3] | Should -Match '^\s+m2\.example\.com\s+Failed\s+0\s+0\s+0\s+0\s+0\s+0\s+0\s+00:00:05$'
            $lines[4] | Should -Be ('  ' + [char] 0x25CF + ' Anmeldungen: 5 (Master 2, Member 3)')
        }

        It 'counts declined terminations in the column Abgelehnt and lists each declined relationship as "nicht beendet" before the sign-ins' {
            $script:SignInTotals = @{ Master = 1; Member = 1 }
            $declined = [System.Collections.Generic.List[string]]::new()
            $declined.Add("Beziehung rel-1 (policyId 'deleted-1', Template (keines))")
            $declined.Add("Beziehung rel-2 (policyId 'tpl-b2', Template Bnk-Tier2-01)")
            $script:DeclinedTerminations = @{ 'member1.example.com' = $declined }
            $results = @(New-MemberResult -Member 'member1.example.com' -Status 'Ready' -Orphans 1 -Empty 1 -TerminationDeclined 2 -Duration ([timespan]::FromSeconds(9)))

            try {
                Write-RunSummary -Result $results
            }
            finally {
                $script:DeclinedTerminations = @{}
            }

            $lines = @(Get-HostLine)
            $lines.Count | Should -Be 6
            $lines[2] | Should -Match '^\s+member1\.example\.com\s+Ready\s+0\s+0\s+0\s+1\s+0\s+0\s+2\s+00:00:09$'
            $lines[3] | Should -BeExactly ('  ' + [char] 0x25CF + " member1.example.com: nicht beendet (Antwort Nein): Beziehung rel-1 (policyId 'deleted-1', Template (keines))")
            $lines[4] | Should -BeExactly ('  ' + [char] 0x25CF + " member1.example.com: nicht beendet (Antwort Nein): Beziehung rel-2 (policyId 'tpl-b2', Template Bnk-Tier2-01)")
            $lines[5] | Should -BeExactly ('  ' + [char] 0x25CF + ' Anmeldungen: 2 (Master 1, Member 1)')
            @($script:HostCalls | Where-Object { $_.Text.Trim() -eq '2' })[0].Color | Should -Be 'Yellow'
        }

        It 'colors the status of the Members and dims zero' {
            Write-RunSummary -Result $script:Results

            @($script:HostCalls | Where-Object { $_.Text.Trim() -eq 'Ready' })[0].Color | Should -Be 'Green'
            @($script:HostCalls | Where-Object { $_.Text.Trim() -eq 'Failed' })[0].Color | Should -Be 'Red'
            @($script:HostCalls | Where-Object { $_.Text.Trim() -eq '0' })[0].Color | Should -Be 'DarkGray'
        }

        It 'prints the table without color and with ASCII rules when the host shows no Unicode' {
            $script:TestStyle = $script:AsciiStyle

            Write-RunSummary -Result $script:Results

            $lines = @(Get-HostLine)
            $lines[1] | Should -Match '^\s+-+ -+ '
            $lines[-1] | Should -Match '^  \[INFO\]  +Anmeldungen: 0 \(Master 0, Member 0\)$'
            @($script:HostCalls | Where-Object { $_.Color -or $_.Background }).Count | Should -Be 0
        }

        It 'leaves the result objects as they were' {
            $before = $script:Results | ConvertTo-Json -Depth 10
            $names = @($script:Results[0].PSObject.Properties.Name)

            Write-RunSummary -Result $script:Results

            ($script:Results | ConvertTo-Json -Depth 10) | Should -Be $before
            @($script:Results[0].PSObject.Properties.Name) | Should -Be $names
            $script:Results[0].Duration | Should -Be '00:01:02'
        }

        It 'prints nothing for an empty run' {
            Write-RunSummary -Result @()

            $script:HostCalls.Count | Should -Be 0
        }
    }

    Context 'remaining time' {
        It 'formats the remaining time and its limit' {
            Get-RemainingTimeText -Lifetime ([pscustomobject]@{ RemainingMinutes = 77; LimitedBy = 'Token' }) | Should -Be 'Restlaufzeit 77 min (begrenzt durch: Token)'
            Get-RemainingTimeText -Lifetime ([pscustomobject]@{ RemainingMinutes = 40; LimitedBy = 'Rolle' }) | Should -Be 'Restlaufzeit 40 min (begrenzt durch: Rolle)'
        }
    }

    Context 'log file' {
        It 'stays plain text whatever the style of the console: no escape sequence, box, symbol or arrow character (<Style>)' -ForEach @(
            @{ Style = 'Unicode' }
            @{ Style = 'Ascii' }
        ) {
            $script:TestStyle = if ($Style -eq 'Unicode') { $script:UnicodeStyle } else { $script:AsciiStyle }
            $script:SignInTotals = @{ Master = 1; Member = 1 }
            Initialize-LogFile -RequestedPath $script:LogFile
            $request = New-BoxRequest -Assignment @(New-BoxAssignment -GroupDisplayName 'GDAP-Bnk-Admins' -GroupId 'g1')
            $results = @(New-MemberResult -Member 'member1.example.com' -Status 'Ready' -Created 1)

            Write-Phase -Title 'MEMBER 1 von 1' -Kind Member
            Write-Phase -Title 'ANNAHME' -Kind Step
            Write-Log -Symbol Done -Message 'fertig'
            Write-Log -Level WARN -Message 'Warnung'
            Write-Log -Level ERROR -Message 'Fehler'
            Write-SignInNotice -Session (New-TestSession -Kind Member)
            Write-RequestSnapshot -Member 'member.example.com' -Request $request -Template (Get-BoxTemplate) -Counter 'Template 1 von 1'
            Write-RunSummary -Result $results

            $content = [System.IO.File]::ReadAllText($script:LogFile)
            $content | Should -Not -Match '[\u001B\u2190-\u21FF\u2500-\u257F\u25A0-\u25FF\u2700-\u27BF]'
            $content | Should -Match '\[INFO\] === MEMBER 1 von 1 ==='
            $content | Should -Match '\[INFO\] --- ANNAHME ---'
            $content | Should -Match '\[WARN\] Warnung'
            $content | Should -Match '\[ERROR\] Fehler'
            $content | Should -Match "\[INFO\] Snapshot des Requests req-1 für member\.example\.com: Template 'Bnk-Tier0-01' \(Version 3\)"
            $content | Should -Match '\[INFO\] -{6,} -{7} -{7}'
            $content | Should -Match '\[INFO\] Anmeldungen: 2 \(Master 1, Member 1\)'
        }
    }
}

Describe 'Get-GovernanceRoleInstance' {
    BeforeEach {
        $script:Reads = [System.Collections.Generic.List[string]]::new()
        $script:Instances = @()
        Mock Get-GraphCollection {
            $script:Reads.Add($Uri)
            $script:Instances
        }
    }

    It 'reads the active assignments with one call and the role definition expanded' {
        Get-GovernanceRoleInstance -Kind Active | Out-Null

        $script:Reads.Count | Should -Be 1
        $script:Reads[0] | Should -Be ($script:RoleAssignmentInstancesEndpoint + '?$expand=roleDefinition($select=id,displayName)')
    }

    It 'reads the eligible assignments with one call from the eligibility endpoint' {
        Get-GovernanceRoleInstance -Kind Eligible | Out-Null

        $script:Reads.Count | Should -Be 1
        $script:Reads[0] | Should -Be ($script:RoleEligibilityInstancesEndpoint + '?$expand=roleDefinition($select=id,displayName)')
    }

    It 'returns only the two governance roles, found by display name and not by ID' {
        $script:Instances = @(
            New-TestInstance -RoleName 'tenant governance administrator' -RoleId $script:TgaId
            New-TestInstance -RoleName 'Global Administrator' -RoleId $script:GaId
            New-TestInstance -RoleName 'User Administrator' -RoleId 'aaaaaaaa-0000-4000-8000-000000000003'
            [pscustomobject]@{ id = 'ohne-Name'; roleDefinitionId = $script:GaId; directoryScopeId = '/' }
        )

        $entries = @(Get-GovernanceRoleInstance -Kind Active)

        $entries.Count | Should -Be 2
        $entries[0].RoleDefinitionId | Should -Be $script:TgaId
        $entries[1].RoleDefinitionId | Should -Be $script:GaId
        $entries[1].RoleName | Should -Be 'Global Administrator'
    }

    It 'skips instances that are scoped, not yet started or already ended' {
        $script:Instances = @(
            $null
            New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Scope '/administrativeUnits/au-1'
            New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Start ([datetime]::UtcNow.AddMinutes(30))
            New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Start ([datetime]::UtcNow.AddHours(-3)) -End ([datetime]::UtcNow.AddMinutes(-1))
            New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(40))
        )

        $entries = @(Get-GovernanceRoleInstance -Kind Active)

        $entries.Count | Should -Be 1
        $entries[0].EndUtc | Should -Not -BeNullOrEmpty
    }

    It 'returns nothing when the account holds neither role' {
        $script:Instances = @(New-TestInstance -RoleName 'User Administrator' -RoleId 'aaaaaaaa-0000-4000-8000-000000000003')

        @(Get-GovernanceRoleInstance -Kind Eligible).Count | Should -Be 0
    }

    It 'returns the assignment type of every instance (Activated, Assigned) and leaves it empty when the field is missing' {
        $script:Instances = @(
            New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -AssignmentType 'Activated'
            New-TestInstance -RoleName $script:GaName -RoleId $script:GaId -AssignmentType 'Assigned'
            New-TestInstance -RoleName $script:GaName -RoleId $script:GaId -AssignmentType $null
        )

        $entries = @(Get-GovernanceRoleInstance -Kind Active)

        $entries.AssignmentType | Should -Be @('Activated', 'Assigned', '')
    }
}

Describe 'Resolve-GovernanceRole' {
    BeforeAll {
        function Get-TestEntry {
            param([string[]] $Role)

            foreach ($key in $Role) {
                $definition = Get-TestRole -Key $key
                ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $definition.Name -RoleId $definition.Id)
            }
        }
    }

    It 'follows the fixed order: <Name>' -ForEach @(
        @{ Name = 'Tenant Governance Administrator active'; Active = @('TGA'); Eligible = @(); Role = 'TGA'; Decision = 'UseActive'; Fallback = $false }
        @{ Name = 'Tenant Governance Administrator eligible'; Active = @(); Eligible = @('TGA'); Role = 'TGA'; Decision = 'Activate'; Fallback = $false }
        @{ Name = 'Global Administrator active only'; Active = @('GA'); Eligible = @(); Role = 'GA'; Decision = 'UseActive'; Fallback = $true }
        @{ Name = 'Tenant Governance Administrator eligible while Global Administrator is active'; Active = @('GA'); Eligible = @('TGA'); Role = 'TGA'; Decision = 'Activate'; Fallback = $false }
        @{ Name = 'both active'; Active = @('TGA', 'GA'); Eligible = @(); Role = 'TGA'; Decision = 'UseActive'; Fallback = $false }
        @{ Name = 'Tenant Governance Administrator active while Global Administrator is eligible'; Active = @('TGA'); Eligible = @('GA'); Role = 'TGA'; Decision = 'UseActive'; Fallback = $false }
        @{ Name = 'both eligible'; Active = @(); Eligible = @('TGA', 'GA'); Role = 'TGA'; Decision = 'Activate'; Fallback = $false }
        @{ Name = 'Global Administrator eligible only'; Active = @(); Eligible = @('GA'); Role = 'GA'; Decision = 'Activate'; Fallback = $true }
        @{ Name = 'neither role'; Active = @(); Eligible = @(); Role = ''; Decision = 'None'; Fallback = $false }
    ) {
        $result = Resolve-GovernanceRole -ActiveRoles @(Get-TestEntry -Role $Active) -EligibleRoles @(Get-TestEntry -Role $Eligible)

        $result.Decision | Should -Be $Decision
        $result.IsFallback | Should -Be $Fallback

        if ($Role) {
            $expected = Get-TestRole -Key $Role
            $result.RoleName | Should -Be $expected.Name
            $result.RoleDefinitionId | Should -Be $expected.Id
            $result.DirectoryScopeId | Should -Be '/'
            $result.Entry.RoleDefinitionId | Should -Be $expected.Id
        }
        else {
            $result.RoleName | Should -Be ''
            $result.Entry | Should -BeNullOrEmpty
        }
    }

    It 'returns every active entry of the chosen role and none of the other role' {
        $first = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(30)))
        $second = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(3)))
        $other = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:GaName -RoleId $script:GaId)

        $result = Resolve-GovernanceRole -ActiveRoles @($first, $other, $second) -EligibleRoles @()

        @($result.ActiveEntries).Count | Should -Be 2
        @($result.ActiveEntries).RoleDefinitionId | Should -Not -Contain $script:GaId
    }

    It 'keeps active and eligible cardinality stable with <Name>' -ForEach @(
        @{ Name = 'zero active and zero eligible'; Active = 0; Eligible = 0; Decision = 'None'; ActiveEntries = 0 }
        @{ Name = 'zero active and one eligible'; Active = 0; Eligible = 1; Decision = 'Activate'; ActiveEntries = 0 }
        @{ Name = 'zero active and several eligible'; Active = 0; Eligible = 2; Decision = 'Activate'; ActiveEntries = 0 }
        @{ Name = 'one active and zero eligible'; Active = 1; Eligible = 0; Decision = 'UseActive'; ActiveEntries = 1 }
        @{ Name = 'several active and zero eligible'; Active = 2; Eligible = 0; Decision = 'UseActive'; ActiveEntries = 2 }
    ) {
        $active = @(
            for ($index = 0; $index -lt $Active; $index++) {
                ConvertTo-ScheduleRoleEntry -Instance (
                    New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(1 + $index))
                )
            }
        )
        $eligible = @(
            for ($index = 0; $index -lt $Eligible; $index++) {
                ConvertTo-ScheduleRoleEntry -Instance (
                    New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(2 + $index))
                )
            }
        )

        $result = Resolve-GovernanceRole -ActiveRoles $active -EligibleRoles $eligible

        $result.Decision | Should -Be $Decision
        ($result.ActiveEntries -is [object[]]) | Should -BeTrue
        $result.ActiveEntries.Count | Should -Be $ActiveEntries
        @($result.ActiveEntries).Count | Should -Be $ActiveEntries
    }

    It 'matches the role names case-insensitively' {
        $entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName 'GLOBAL ADMINISTRATOR' -RoleId $script:GaId)

        (Resolve-GovernanceRole -ActiveRoles @($entry) -EligibleRoles @()).Decision | Should -Be 'UseActive'
    }
}

Describe 'Write-RoleFallbackWarning' {
    BeforeEach {
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
    }

    # Vor der Korrektur las die Funktion die Menge über Get-SafeProperty: Eine Menge mit genau einer Rolle kam als [string]
    # zurück, und .Add() warf "[System.String] enthält keine Methode mit dem Namen 'Add'" (der Fehler des Live-Laufs).
    It 'warns at most once per role and never throws on a real session with <Label> remembered before' -ForEach @(
        @{ Label = 'no role'; Before = @() }
        @{ Label = 'exactly one role'; Before = @('Global Administrator') }
        @{ Label = 'several roles'; Before = @('Global Administrator', 'Tenant Governance Relationship Administrator', 'Tenant Governance Administrator') }
    ) {
        $session = New-TestSession -Kind Member

        foreach ($role in @($Before)) {
            Write-RoleFallbackWarning -Session $session -RoleDisplayName $role -Message "Rückfall auf '$role' (vorher)"
        }

        { Write-RoleFallbackWarning -Session $session -RoleDisplayName $script:GaName -Message "Rückfall auf '$($script:GaName)' (erneut)" } | Should -Not -Throw
        { Write-RoleFallbackWarning -Session $session -RoleDisplayName $script:GaName -Message "Rückfall auf '$($script:GaName)' (erneut)" } | Should -Not -Throw

        $expectedAgain = if (@($Before) -contains $script:GaName) { 0 } else { 1 }
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*(erneut)' }).Count | Should -Be $expectedAgain
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be (@($Before).Count + $expectedAgain)
        $stored = $session.FallbackWarnedRoles
        ($stored -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
        $stored.Count | Should -Be @(@(@($Before) + $script:GaName) | Select-Object -Unique).Count
    }

    It 'turns a stored value of another shape (<Label>) into a set, keeps the roles in it and warns only for a new role' -ForEach @(
        @{ Label = 'property missing'; Dictionary = $false; HasValue = $false; Value = $null; Warned = 1; Count = 1 }
        @{ Label = '$null'; Dictionary = $false; HasValue = $true; Value = $null; Warned = 1; Count = 1 }
        @{ Label = 'one role as [string]'; Dictionary = $false; HasValue = $true; Value = 'Global Administrator'; Warned = 0; Count = 1 }
        @{ Label = 'several roles as an array'; Dictionary = $false; HasValue = $true; Value = @('Global Administrator', 'Tenant Governance Relationship Administrator'); Warned = 0; Count = 2 }
        @{ Label = 'hashtable session without the key'; Dictionary = $true; HasValue = $false; Value = $null; Warned = 1; Count = 1 }
        @{ Label = 'hashtable session with one role as [string]'; Dictionary = $true; HasValue = $true; Value = 'global administrator'; Warned = 0; Count = 1 }
    ) {
        $session = if ($Dictionary) { @{ TenantFqdn = 'member.example.com' } } else { [pscustomobject]@{ TenantFqdn = 'member.example.com' } }

        if ($HasValue) {
            if ($Dictionary) {
                $session['FallbackWarnedRoles'] = $Value
            }
            else {
                $session | Add-Member -NotePropertyName 'FallbackWarnedRoles' -NotePropertyValue $Value
            }
        }

        { Write-RoleFallbackWarning -Session $session -RoleDisplayName $script:GaName -Message 'Rückfall' } | Should -Not -Throw
        { Write-RoleFallbackWarning -Session $session -RoleDisplayName $script:GaName -Message 'Rückfall' } | Should -Not -Throw

        @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be $Warned
        # Direkte Zuweisung statt "$stored = if (...)": Die Ausgabe einer if-Anweisung würde die Menge aufrollen.
        if ($Dictionary) {
            $stored = $session['FallbackWarnedRoles']
        }
        else {
            $stored = $session.FallbackWarnedRoles
        }

        ($stored -is [System.Collections.Generic.HashSet[string]]) | Should -BeTrue
        $stored.Count | Should -Be $Count
        $stored.Contains($script:GaName) | Should -BeTrue
    }
}

Describe 'Governance role IDs of the Master session (delegation)' {
    BeforeEach {
        $script:GovernanceRoleIds = @{}
    }

    Context 'Register-GovernanceRoleId' {
        It 'remembers both governance roles by display name, lower-cased, whatever the case of the name' {
            Register-GovernanceRoleId -Name 'tenant governance administrator' -Id 'AAAAAAAA-0000-4000-8000-000000000001'
            Register-GovernanceRoleId -Name ' Global Administrator ' -Id $script:GaId

            $script:GovernanceRoleIds.Count | Should -Be 2
            $script:GovernanceRoleIds['Tenant Governance Administrator'] | Should -BeExactly $script:TgaId
            $script:GovernanceRoleIds['Global Administrator'] | Should -BeExactly $script:GaId
        }

        It 'keeps the first ID of a role' {
            Register-GovernanceRoleId -Name $script:TgaName -Id $script:TgaId
            Register-GovernanceRoleId -Name $script:TgaName -Id 'bbbbbbbb-0000-4000-8000-000000000009'

            $script:GovernanceRoleIds['Tenant Governance Administrator'] | Should -BeExactly $script:TgaId
        }

        It 'ignores <Why>' -ForEach @(
            @{ Why = 'another role'; Name = 'Cloud Application Administrator'; Id = '158c047a-c907-4556-b7ef-446551a6b5f7' }
            @{ Why = 'a name without a value'; Name = ''; Id = 'aaaaaaaa-0000-4000-8000-000000000001' }
            @{ Why = 'an ID that is no GUID'; Name = 'Global Administrator'; Id = 'not-a-guid' }
            @{ Why = 'an empty ID'; Name = 'Global Administrator'; Id = '' }
        ) {
            Register-GovernanceRoleId -Name $Name -Id $Id

            $script:GovernanceRoleIds.Count | Should -Be 0
        }
    }

    Context 'Register-SnapshotRoleId' {
        It 'remembers the governance roles that the role templates of a snapshot name, and nothing else' {
            $snapshot = [pscustomobject]@{
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ roleTemplates = @([pscustomobject]@{ id = $script:GaId; name = 'Global Administrator' }) }
                    [pscustomobject]@{
                        roleTemplates = @(
                            [pscustomobject]@{ id = '158c047a-c907-4556-b7ef-446551a6b5f7'; name = 'Cloud Application Administrator' }
                            [pscustomobject]@{ id = $script:TgaId; name = 'Tenant Governance Administrator' }
                        )
                    }
                )
            }

            Register-SnapshotRoleId -Snapshot $snapshot

            $script:GovernanceRoleIds.Count | Should -Be 2
            $script:GovernanceRoleIds['Global Administrator'] | Should -Be $script:GaId
            $script:GovernanceRoleIds['Tenant Governance Administrator'] | Should -Be $script:TgaId
        }

        It 'does nothing for <Why>' -ForEach @(
            @{ Why = 'no snapshot'; Snapshot = $null }
            @{ Why = 'a snapshot without role assignments'; Snapshot = [pscustomobject]@{ policyId = 'x' } }
            @{ Why = 'an assignment without role templates'; Snapshot = [pscustomobject]@{ delegatedAdministrationRoleAssignments = @([pscustomobject]@{ group = [pscustomobject]@{ id = 'g' } }) } }
            @{ Why = 'a role template without a name'; Snapshot = [pscustomobject]@{ delegatedAdministrationRoleAssignments = @([pscustomobject]@{ roleTemplates = @([pscustomobject]@{ id = 'aaaaaaaa-0000-4000-8000-000000000002' }) }) } }
        ) {
            { Register-SnapshotRoleId -Snapshot $Snapshot } | Should -Not -Throw

            $script:GovernanceRoleIds.Count | Should -Be 0
        }
    }

    Context 'Resolve-DelegatedRole' {
        BeforeEach {
            Register-GovernanceRoleId -Name $script:TgaName -Id $script:TgaId
            Register-GovernanceRoleId -Name $script:GaName -Id $script:GaId
            Mock Invoke-Graph {}
        }

        It 'finds Tenant Governance Administrator in the claim wids' {
            $result = Resolve-DelegatedRole -Claims (New-TestClaims -Wids @('11111111-1111-1111-1111-111111111111', $script:TgaId))

            $result.Decision | Should -Be 'Delegated'
            $result.RoleName | Should -Be $script:TgaName
            $result.RoleDefinitionId | Should -Be $script:TgaId
            $result.IsFallback | Should -BeFalse
        }

        It 'falls back to Global Administrator, which is marked as the fallback' {
            $result = Resolve-DelegatedRole -Claims (New-TestClaims -Wids @($script:GaId))

            $result.Decision | Should -Be 'Delegated'
            $result.RoleName | Should -Be $script:GaName
            $result.RoleDefinitionId | Should -Be $script:GaId
            $result.IsFallback | Should -BeTrue
        }

        It 'keeps the fixed order: Tenant Governance Administrator wins when both roles are in wids' {
            $result = Resolve-DelegatedRole -Claims (New-TestClaims -Wids @($script:GaId, $script:TgaId))

            $result.RoleName | Should -Be $script:TgaName
            $result.IsFallback | Should -BeFalse
        }

        It 'compares the IDs without regard to case' {
            $result = Resolve-DelegatedRole -Claims (New-TestClaims -Wids @($script:TgaId.ToUpperInvariant()))

            $result.Decision | Should -Be 'Delegated'
            $result.RoleDefinitionId | Should -BeExactly $script:TgaId
        }

        It 'finds nothing when wids holds neither role: <Why>' -ForEach @(
            @{ Why = 'other roles'; Wids = @('158c047a-c907-4556-b7ef-446551a6b5f7') }
            @{ Why = 'no roles'; Wids = @() }
        ) {
            $result = Resolve-DelegatedRole -Claims (New-TestClaims -Wids $Wids)

            $result.Decision | Should -Be 'None'
            $result.RoleName | Should -BeExactly ''
            $result.RoleDefinitionId | Should -BeExactly ''
            $result.IsFallback | Should -BeFalse
        }

        It 'finds nothing for a role whose ID the Master session did not learn' {
            $script:GovernanceRoleIds = @{}
            Register-GovernanceRoleId -Name $script:TgaName -Id $script:TgaId

            (Resolve-DelegatedRole -Claims (New-TestClaims -Wids @($script:GaId))).Decision | Should -Be 'None'
        }

        It 'finds nothing at all while the Master session has learned no ID' {
            $script:GovernanceRoleIds = @{}

            (Resolve-DelegatedRole -Claims (New-TestClaims -Wids @($script:TgaId, $script:GaId))).Decision | Should -Be 'None'
        }

        It 'reads and calls nothing' {
            Resolve-DelegatedRole -Claims (New-TestClaims -Wids @($script:TgaId)) | Out-Null

            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }
    }

    Context 'Test-MasterAccount' {
        It 'is true for an account of the Master tenant that signs in to another tenant' {
            $claims = New-TestClaims -TenantId $script:MemberId -HomeTenantId $script:MasterId

            Test-MasterAccount -Claims $claims -MasterTenantId $script:MasterId | Should -BeTrue
        }

        It 'compares the tenant IDs without regard to case' {
            $claims = New-TestClaims -TenantId $script:MemberId -HomeTenantId $script:MasterId.ToUpperInvariant()

            Test-MasterAccount -Claims $claims -MasterTenantId $script:MasterId | Should -BeTrue
        }

        It 'is false for an account of the tenant of the token' {
            $claims = New-TestClaims -TenantId $script:MemberId -HomeTenantId $script:MemberId

            Test-MasterAccount -Claims $claims -MasterTenantId $script:MasterId | Should -BeFalse
        }

        It 'is false for an account of a third tenant' {
            $claims = New-TestClaims -TenantId $script:MemberId -HomeTenantId '00000000-0000-0000-0000-0000000000c3'

            Test-MasterAccount -Claims $claims -MasterTenantId $script:MasterId | Should -BeFalse
        }

        It 'is false when idp names no tenant at all (for example a Microsoft account)' {
            $claims = New-TestClaims -TenantId $script:MemberId
            $claims.HomeTenantId = ''

            Test-MasterAccount -Claims $claims -MasterTenantId $script:MasterId | Should -BeFalse
        }

        It 'is false for claims without a home tenant' {
            Test-MasterAccount -Claims ([pscustomobject]@{ TenantId = $script:MemberId }) -MasterTenantId $script:MasterId | Should -BeFalse
        }

        It 'is false when the Master tenant is not known' {
            $claims = New-TestClaims -TenantId $script:MemberId -HomeTenantId $script:MasterId

            Test-MasterAccount -Claims $claims -MasterTenantId '' | Should -BeFalse
        }

        It 'is false when neither the home tenant nor the Master tenant is known' {
            $claims = New-TestClaims -TenantId $script:MemberId
            $claims.HomeTenantId = ''

            Test-MasterAccount -Claims $claims -MasterTenantId '' | Should -BeFalse
        }

        It 'is false when the token is issued in the Master tenant itself' {
            $claims = New-TestClaims -TenantId $script:MasterId -HomeTenantId $script:MasterId

            Test-MasterAccount -Claims $claims -MasterTenantId $script:MasterId | Should -BeFalse
        }
    }

    Context 'Test-NoUserObjectFailure' {
        It 'recognizes the HTTP 400 for an account without a user object' {
            $record = New-TestGraphError -StatusCode 400 -Code 'Request_BadRequest' -Message $global:HandshakeTest.NoUserObjectMessage

            Test-NoUserObjectFailure -ErrorRecord $record | Should -BeTrue
        }

        It 'recognizes each wording of the rejection on its own: <Text>' -ForEach @(
            @{ Text = 'Current authenticated context is not valid for this request.' }
            @{ Text = '/me requires a signed-in user' }
        ) {
            $record = New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message $Text

            Test-NoUserObjectFailure -ErrorRecord $record | Should -BeTrue
        }

        It 'does not take another HTTP 400 for it' {
            $record = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'The following policy rules failed: ["ExpirationRule"]'

            Test-NoUserObjectFailure -ErrorRecord $record | Should -BeFalse
        }

        It 'counts only HTTP 400: the same text with HTTP 403 or without a response is something else' -ForEach @(403, 0) {
            $record = New-TestGraphError -StatusCode $_ -Code 'Request_BadRequest' -Message $global:HandshakeTest.NoUserObjectMessage
            $record.Exception.Data['GraphStatusCode'] = $_

            Test-NoUserObjectFailure -ErrorRecord $record | Should -BeFalse
        }
    }

    Context 'Get-RoleUsedText' {
        It 'names the role as it is when the script got it from PIM' {
            $session = New-ConnectedSession -Kind Member
            $session.RoleName = $script:TgaName

            Get-RoleUsedText -Session $session | Should -Be 'Tenant Governance Administrator'
        }

        It 'adds (Delegation) to a role that came through the token' {
            $session = New-ConnectedSession -Kind Member
            $session.RoleName = $script:GaName
            $session.RoleDelegated = $true

            Get-RoleUsedText -Session $session | Should -Be 'Global Administrator (Delegation)'
        }

        It 'shows nothing for a session without a role, delegated or not' {
            $session = New-ConnectedSession -Kind Member

            Get-RoleUsedText -Session $session | Should -BeExactly ''
            $session.RoleDelegated = $true
            Get-RoleUsedText -Session $session | Should -BeExactly ''
        }

        It 'reads a session object without the delegation flag as not delegated' {
            Get-RoleUsedText -Session ([pscustomobject]@{ RoleName = $script:TgaName }) | Should -Be 'Tenant Governance Administrator'
        }
    }

    Context 'Test-RoleActivatedInRun' {
        It 'is true when this run activated the role of the tenant or the role for terminating, and false otherwise' {
            $session = New-ConnectedSession -Kind Member
            Test-RoleActivatedInRun -Session $session | Should -BeFalse

            $session.RoleActivated = $true
            Test-RoleActivatedInRun -Session $session | Should -BeTrue

            $session.RoleActivated = $false
            $session.TerminationRoleActivated = $true
            Test-RoleActivatedInRun -Session $session | Should -BeTrue
        }

        It 'reads no session and a session object without the termination field as not activated' {
            Test-RoleActivatedInRun -Session $null | Should -BeFalse
            Test-RoleActivatedInRun -Session ([pscustomobject]@{ RoleActivated = $false }) | Should -BeFalse
            Test-RoleActivatedInRun -Session ([pscustomobject]@{ RoleActivated = $true }) | Should -BeTrue
        }
    }
}

Describe 'Get-RoleEndUtc' {
    It 'returns the latest end among all entries of the role' {
        $entries = @(
            [pscustomobject]@{ EndUtc = [datetime]::UtcNow.AddMinutes(10) }
            [pscustomobject]@{ EndUtc = [datetime]::UtcNow.AddMinutes(90) }
            [pscustomobject]@{ EndUtc = [datetime]::UtcNow.AddMinutes(45) }
        )

        Get-RoleEndUtc -Entries $entries | Should -Be $entries[1].EndUtc
    }

    It 'returns the single end' {
        $end = [datetime]::UtcNow.AddMinutes(25)

        Get-RoleEndUtc -Entries @([pscustomobject]@{ EndUtc = $end }) | Should -Be $end
    }

    It 'returns nothing (unbounded) when one assignment has no end' {
        $entries = @(
            [pscustomobject]@{ EndUtc = [datetime]::UtcNow.AddMinutes(10) }
            [pscustomobject]@{ EndUtc = $null }
        )

        Get-RoleEndUtc -Entries $entries | Should -BeNullOrEmpty
    }

    It 'returns nothing for no entries' {
        Get-RoleEndUtc -Entries @() | Should -BeNullOrEmpty
    }
}

Describe 'Get-RoleLifetime' {
    BeforeAll {
        $script:Reference = [datetime]::SpecifyKind([datetime]'2026-03-01 12:00:00', [System.DateTimeKind]::Utc)
    }

    It 'is too short below 15 minutes and enough from exactly 15 minutes: <Seconds> seconds are <Minutes> minutes' -ForEach @(
        @{ Seconds = 240; Minutes = 4; TooShort = $true }
        @{ Seconds = 899; Minutes = 14; TooShort = $true }
        @{ Seconds = 900; Minutes = 15; TooShort = $false }
        @{ Seconds = 5400; Minutes = 90; TooShort = $false }
    ) {
        $entries = @([pscustomobject]@{ EndUtc = $script:Reference.AddSeconds($Seconds) })

        $result = Get-RoleLifetime -Entries $entries -ReferenceUtc $script:Reference

        $result.Minutes | Should -Be $Minutes
        $result.TooShort | Should -Be $TooShort
        $result.EndUtc | Should -Be $entries[0].EndUtc
    }

    It 'counts from the latest end among several active assignments' {
        $entries = @(
            [pscustomobject]@{ EndUtc = $script:Reference.AddMinutes(4) }
            [pscustomobject]@{ EndUtc = $script:Reference.AddMinutes(10).AddSeconds(30) }
        )

        $result = Get-RoleLifetime -Entries $entries -ReferenceUtc $script:Reference

        $result.Minutes | Should -Be 10
        $result.TooShort | Should -BeTrue
    }

    It 'treats a role as unbounded, and never as too short, when one assignment has no end' {
        $entries = @(
            [pscustomobject]@{ EndUtc = $script:Reference.AddMinutes(4) }
            [pscustomobject]@{ EndUtc = $null }
        )

        $result = Get-RoleLifetime -Entries $entries -ReferenceUtc $script:Reference

        $result.EndUtc | Should -BeNullOrEmpty
        $result.Minutes | Should -BeNullOrEmpty
        $result.TooShort | Should -BeFalse
    }

    It 'reports 0 minutes for an end in the past' {
        $result = Get-RoleLifetime -Entries @([pscustomobject]@{ EndUtc = $script:Reference.AddMinutes(-3) }) -ReferenceUtc $script:Reference

        $result.Minutes | Should -Be 0
        $result.TooShort | Should -BeTrue
    }

    It 'selects the latest lifetime with <Count> active assignment(s), including scalar input' -ForEach @(
        @{ Count = 0; ExpectedMinutes = $null }
        @{ Count = 1; ExpectedMinutes = 10 }
        @{ Count = 3; ExpectedMinutes = 30 }
    ) {
        $entries = @(
            for ($index = 0; $index -lt $Count; $index++) {
                [pscustomobject]@{ EndUtc = $script:Reference.AddMinutes(10 * ($index + 1)) }
            }
        )
        $entryInput = if ($Count -eq 1) { $entries[0] } else { $entries }

        $result = Get-RoleLifetime -Entries $entryInput -ReferenceUtc $script:Reference

        $result.Minutes | Should -Be $ExpectedMinutes
    }
}

Describe 'Assert-RoleRenewable' {
    BeforeAll {
        $script:Reference = [datetime]::SpecifyKind([datetime]'2026-03-01 12:00:00', [System.DateTimeKind]::Utc)

        function New-RenewalEntry {
            param(
                [AllowNull()]
                [object] $AssignmentType = 'Activated',

                [double] $StartedMinutesAgo = 60,

                [double] $EndsInMinutes = 4
            )

            $instanceParameters = @{
                RoleName       = $script:TgaName
                RoleId         = $script:TgaId
                Start          = $script:Reference.AddMinutes(-$StartedMinutesAgo)
                End            = $script:Reference.AddMinutes($EndsInMinutes)
                AssignmentType = $AssignmentType
            }

            return ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance @instanceParameters)
        }

        function Invoke-RenewalCheck {
            param([object[]] $Entries)

            $lifetime = Get-RoleLifetime -Entries $Entries -ReferenceUtc $script:Reference

            Assert-RoleRenewable -Entries $Entries -Lifetime $lifetime -TenantFqdn 'member.example.com' -ReferenceUtc $script:Reference
        }
    }

    It 'accepts a PIM activation that started 6 minutes ago' {
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -StartedMinutesAgo 6) } | Should -Not -Throw
    }

    It 'accepts exactly 5 minutes after the start and refuses 299 seconds' {
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -StartedMinutesAgo 5) } | Should -Not -Throw
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -StartedMinutesAgo (299 / 60)) } | Should -Throw -ExpectedMessage '*noch 1 Minuten warten*'
    }

    It 'stops within 5 minutes of the start, says how long to wait and that nothing was deactivated' -ForEach @(
        @{ Started = 0; Age = 0; Wait = 5 }
        @{ Started = 2; Age = 2; Wait = 3 }
        @{ Started = 4.5; Age = 4; Wait = 1 }
    ) {
        $failure = $null

        try {
            Invoke-RenewalCheck -Entries @(New-RenewalEntry -StartedMinutesAgo $Started)
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -BeLike "*'Tenant Governance Administrator' in 'member.example.com' wurde erst vor $Age Minuten aktiviert*"
        $failure | Should -BeLike '*endet in 4 Minuten (erforderlich sind mindestens 15)*'
        $failure | Should -BeLike '*PIM erlaubt das Deaktivieren frühestens 5 Minuten nach der Aktivierung*'
        $failure | Should -BeLike "*Bitte noch $Wait Minuten warten und das Skript dann erneut starten*"
        $failure | Should -BeLike '*Es wurde nichts deaktiviert*'
    }

    It 'counts the latest start among several activations' {
        $entries = @(New-RenewalEntry -StartedMinutesAgo 60; New-RenewalEntry -StartedMinutesAgo 1)

        { Invoke-RenewalCheck -Entries $entries } | Should -Throw -ExpectedMessage '*noch 4 Minuten warten*'
    }

    It 'stops for a direct active assignment (Assigned) that is not a PIM activation' {
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -AssignmentType 'Assigned') } |
            Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' in 'member.example.com' ist aktiv*endet in 4 Minuten*direkt als aktiv zugewiesen (assignmentType 'Assigned')*erneuert nur PIM-Aktivierungen*Administrator muss die Zuweisung verlängern*Es wurde nichts deaktiviert*"
    }

    It 'stops when the assignment type cannot be told: <Name>' -ForEach @(
        @{ Name = 'field missing'; Type = $null; Shown = 'leer' }
        @{ Name = 'empty'; Type = ''; Shown = 'leer' }
        @{ Name = 'unknown value'; Type = 'unknownFutureValue'; Shown = "'unknownFutureValue'" }
    ) {
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -AssignmentType $Type) } |
            Should -Throw -ExpectedMessage "*nicht erkennbar (assignmentType $Shown)*erneuert nur PIM-Aktivierungen*"
    }

    It 'stops when only one of several active assignments is not a PIM activation' {
        $entries = @(New-RenewalEntry; New-RenewalEntry -AssignmentType 'Assigned')

        { Invoke-RenewalCheck -Entries $entries } | Should -Throw -ExpectedMessage "*assignmentType 'Assigned'*"
    }

    It 'compares the assignment type without regard to case' {
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -AssignmentType 'activated') } | Should -Not -Throw
    }

    It 'stops when the start of the activation is missing, because the 5 minutes cannot be checked' {
        $entry = New-RenewalEntry
        $entry.StartUtc = $null

        { Invoke-RenewalCheck -Entries @($entry) } |
            Should -Throw -ExpectedMessage '*Beginn der Aktivierung ist nicht lesbar (startDateTime fehlt)*Es wurde nichts deaktiviert*'
    }

    It 'checks the assignment type before the start' {
        { Invoke-RenewalCheck -Entries @(New-RenewalEntry -AssignmentType 'Assigned' -StartedMinutesAgo 1) } |
            Should -Throw -ExpectedMessage "*assignmentType 'Assigned'*"
    }
}

Describe 'Get-RoleActivatedMinutes' {
    BeforeAll {
        function New-GrantedEntry {
            param(
                [AllowNull()]
                [object] $StartMinutesAgo = 0,

                [AllowNull()]
                [object] $EndMinutesAhead = 120
            )

            $now = [datetime]::UtcNow
            $instanceParameters = @{
                RoleName = $script:TgaName
                RoleId   = $script:TgaId
                Start    = if ($null -eq $StartMinutesAgo) { $now } else { $now.AddMinutes(-[double] $StartMinutesAgo) }
                End      = if ($null -eq $EndMinutesAhead) { $null } else { $now.AddMinutes([double] $EndMinutesAhead) }
            }
            $instance = New-TestInstance @instanceParameters
            $entry = ConvertTo-ScheduleRoleEntry -Instance $instance

            if ($null -eq $StartMinutesAgo) {
                $entry.StartUtc = $null
            }

            return $entry
        }
    }

    It 'returns the duration of the new assignment, end minus start, in whole minutes' {
        Get-RoleActivatedMinutes -Entries @(New-GrantedEntry -StartMinutesAgo 0 -EndMinutesAhead 480) | Should -Be 480
        Get-RoleActivatedMinutes -Entries @(New-GrantedEntry -StartMinutesAgo 2 -EndMinutesAhead 118) | Should -Be 120
    }

    It 'rounds seconds to the nearest minute instead of cutting them off' {
        $reference = [datetime]::UtcNow
        $instance = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Start $reference -End $reference.AddMinutes(90).AddSeconds(-20)

        Get-RoleActivatedMinutes -Entries @(ConvertTo-ScheduleRoleEntry -Instance $instance) | Should -Be 90
    }

    It 'takes the entry with the latest end when the role has several assignments' {
        $entries = @(
            New-GrantedEntry -StartMinutesAgo 0 -EndMinutesAhead 60
            New-GrantedEntry -StartMinutesAgo 0 -EndMinutesAhead 240
        )

        Get-RoleActivatedMinutes -Entries $entries | Should -Be 240
    }

    It 'counts from the reference time when the start is missing' {
        $reference = [datetime]::UtcNow
        $instance = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End $reference.AddMinutes(45)
        $entry = ConvertTo-ScheduleRoleEntry -Instance $instance
        $entry.StartUtc = $null

        Get-RoleActivatedMinutes -Entries @($entry) -ReferenceUtc $reference | Should -Be 45
    }

    It 'returns nothing for a role without an end and for no entries' {
        Get-RoleActivatedMinutes -Entries @(New-GrantedEntry -EndMinutesAhead $null) | Should -BeNullOrEmpty
        Get-RoleActivatedMinutes -Entries @() | Should -BeNullOrEmpty
        Get-RoleActivatedMinutes -Entries @(New-GrantedEntry -EndMinutesAhead 60; New-GrantedEntry -EndMinutesAhead $null) | Should -BeNullOrEmpty
    }
}

Describe 'Assert-RenewalRequested' {
    BeforeEach {
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)
        $script:Lifetime = [pscustomobject]@{ EndUtc = [datetime]::UtcNow.AddMinutes(4); Minutes = 4; TooShort = $true }
    }

    It 'lets the renewal go on with -RenewExpiringRole' {
        { Assert-RenewalRequested -Lifetime $script:Lifetime -RoleEntry $script:Entry -TenantFqdn 'member.example.com' -RenewExpiringRole } |
            Should -Not -Throw
    }

    It 'stops without -RenewExpiringRole and says to deactivate the role in the portal and run the script again' {
        $failure = $null

        try {
            Assert-RenewalRequested -Lifetime $script:Lifetime -RoleEntry $script:Entry -TenantFqdn 'member.example.com'
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -BeLike "Die Rolle 'Tenant Governance Administrator' in 'member.example.com' ist aktiv und endet in 4 Minuten (erforderlich sind mindestens 15).*"
        $failure | Should -BeLike '*deaktiviert eine aktive Rolle nur mit -RenewExpiringRole*'
        $failure | Should -BeLike '*im Entra Admin Center*deaktivieren und das Skript erneut starten; es aktiviert die Rolle dann selbst*'
        $failure | Should -BeLike '*Es wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'
    }

    It 'is off by default: the switch has to be named' {
        { Assert-RenewalRequested -Lifetime $script:Lifetime -RoleEntry $script:Entry -TenantFqdn 'member.example.com' -RenewExpiringRole:$false } |
            Should -Throw -ExpectedMessage '*-RenewExpiringRole*'
    }

    It 'says nothing that Graph would call a 403' {
        $failure = $null

        try {
            Assert-RenewalRequested -Lifetime $script:Lifetime -RoleEntry $script:Entry -TenantFqdn 'member.example.com'
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Not -Match '403|Forbidden|Insufficient privileges|Authorization_RequestDenied'
    }
}

Describe 'Resolve-ActivationDuration' {
    BeforeEach {
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)
    }

    It 'sends no duration when the operator gave none, says so, and does not read anything' {
        $result = Resolve-ActivationDuration -RoleEntry $script:Entry -TenantFqdn 'member.example.com'

        $result.Minutes | Should -BeNullOrEmpty
        $result.Source | Should -Be 'Tenant'
        @($script:Logged.Message) | Should -Be @('Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)')
        Should -Invoke Write-Log -Times 1 -Exactly
    }

    It 'sends the operator value as it is, even a long one, and logs the source' -ForEach @(
        @{ Minutes = 16 }
        @{ Minutes = 90 }
        @{ Minutes = 480 }
        @{ Minutes = 1440 }
    ) {
        $result = Resolve-ActivationDuration -RoleEntry $script:Entry -TenantFqdn 'member.example.com' -OperatorMinutes $Minutes

        $result.Minutes | Should -Be $Minutes
        $result.Source | Should -Be 'Operator'
        @($script:Logged.Message) | Should -Be @("Aktivierungsdauer: $Minutes Minuten (Vorgabe des Operators)")
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
    }

    It 'stops when the operator value is not longer than the 15 minutes every tenant needs: <Minutes>' -ForEach @(
        @{ Minutes = 1 }
        @{ Minutes = 10 }
        @{ Minutes = 15 }
    ) {
        $failure = $null

        try {
            Resolve-ActivationDuration -RoleEntry $script:Entry -TenantFqdn 'member.example.com' -OperatorMinutes $Minutes
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -BeLike "Die vorgegebene Aktivierungsdauer von $Minutes Minuten (-RoleActivationDurationMinutes) genügt nicht*mindestens 15 Minuten*länger als 15 Minuten*"
        $failure | Should -BeLike "*Die Rolle 'Tenant Governance Administrator' in 'member.example.com' wurde weder aktiviert noch deaktiviert*erhöhen oder weglassen*"
    }

    It 'accepts 16 minutes: after the sign-in the 15 minutes can still be met, with exactly 15 they never could' {
        (Resolve-ActivationDuration -RoleEntry $script:Entry -TenantFqdn 'member.example.com' -OperatorMinutes 16).Minutes | Should -Be 16
    }

    It 'has no policy to read and no maximum to cap against' {
        (Get-Command -Name Resolve-ActivationDuration).Parameters.Keys | Should -Not -Contain 'Policy'
        (Get-Command -Name Resolve-ActivationDuration).Parameters.Keys | Should -Not -Contain 'PolicyMaximum'
    }
}

Describe 'Get-PimFailureMessage' {
    It 'speaks of the governance role when no role entry is known' {
        $record = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'ExpirationRule: maximum allowed duration'

        Get-PimFailureMessage -ErrorRecord $record -RoleEntry $null | Should -Match "Rolle 'Governance-Rolle'"
    }

    It 'names the role in the HTTP 403 hint' {
        $record = New-TestGraphError -StatusCode 403

        Get-PimFailureMessage -ErrorRecord $record | Should -Match 'HTTP 403.*RoleEligibilitySchedule\.Read\.Directory'
    }

    It 'reports the ExpirationRule refusal with the requested duration and the answer of the tenant' {
        $record = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'The following policy rules failed: ["ExpirationRule"]'
        $entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)

        $message = Get-PimFailureMessage -ErrorRecord $record -RoleEntry $entry -DurationMinutes 600

        $message | Should -BeLike "Die PIM-Aktivierung der Rolle 'Tenant Governance Administrator' wurde abgelehnt (ExpirationRule): Die angeforderte Dauer von 600 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig (Höchstdauer der Richtlinie oder Ende der Berechtigung). *"
        $message.Contains("Meldung des Tenants: error.code='RoleAssignmentRequestPolicyValidationFailed', error.message='The following policy rules failed: [""ExpirationRule""]'.") | Should -BeTrue
        $message | Should -BeLike '*Bitte -RoleActivationDurationMinutes verringern oder weglassen.'
    }

    It 'does not name a duration when none was requested' {
        $record = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'ExpirationRule'

        Get-PimFailureMessage -ErrorRecord $record | Should -BeLike '*(ExpirationRule): Die angeforderte Dauer ist nach der PIM-Richtlinie*'
    }
}

Describe 'Enable-GovernancePimRole' {
    BeforeEach {
        $script:Posted = $null
        $script:PimResponse = [pscustomobject]@{ id = 'request-1'; status = 'Provisioned' }
        $script:PimFailure = $null
        Mock Invoke-Graph {
            $script:Posted = [pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body }

            if ($null -ne $script:PimFailure) {
                throw $script:PimFailure
            }

            $script:PimResponse
        }
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:GaName -RoleId $script:GaId)
        $script:PimParameters = @{
            PrincipalId     = $script:PrincipalId
            RoleEntry       = $script:Entry
            DurationMinutes = 60
            Justification   = 'Test'
        }
        $script:NoDurationParameters = @{
            PrincipalId   = $script:PrincipalId
            RoleEntry     = $script:Entry
            Justification = 'Test'
        }
    }

    It 'posts selfActivate for the resolved role entry' {
        $script:PimParameters.DurationMinutes = 90

        $result = Enable-GovernancePimRole @script:PimParameters

        $result.AlreadyActive | Should -BeFalse
        $result.Status | Should -Be 'Provisioned'
        $script:Posted.Method | Should -Be 'POST'
        $script:Posted.Uri | Should -Be $script:RoleAssignmentRequestsEndpoint
        $script:Posted.Body.action | Should -Be 'selfActivate'
        $script:Posted.Body.principalId | Should -Be $script:PrincipalId
        $script:Posted.Body.roleDefinitionId | Should -Be $script:GaId
        $script:Posted.Body.directoryScopeId | Should -Be '/'
        $script:Posted.Body.justification | Should -Be 'Test'
        $script:Posted.Body.scheduleInfo.expiration.type | Should -Be 'AfterDuration'
        $script:Posted.Body.scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
        $script:Posted.Body.Contains('ticketInfo') | Should -BeFalse
    }

    It 'sends no duration of its own when none is given: no scheduleInfo at all' {
        $result = Enable-GovernancePimRole @script:NoDurationParameters

        $result.AlreadyActive | Should -BeFalse
        $script:Posted.Body.action | Should -Be 'selfActivate'
        $script:Posted.Body.Contains('scheduleInfo') | Should -BeFalse
        @($script:Posted.Body.Keys) | Should -Be @('action', 'principalId', 'roleDefinitionId', 'directoryScopeId', 'justification')
        Should -Invoke Invoke-Graph -Times 1 -Exactly
    }

    It 'requests exactly the duration it is given: <Minutes> minutes as <Duration>' -ForEach @(
        @{ Minutes = 30; Duration = 'PT30M' }
        @{ Minutes = 120; Duration = 'PT2H' }
        @{ Minutes = 480; Duration = 'PT8H' }
        @{ Minutes = 1440; Duration = 'P1D' }
    ) {
        $script:PimParameters.DurationMinutes = $Minutes

        Enable-GovernancePimRole @script:PimParameters | Out-Null

        $script:Posted.Body.scheduleInfo.expiration.duration | Should -Be $Duration
    }

    It 'has no default duration: it is optional and refuses 0 and more than 1440 minutes' {
        $parameter = (Get-Command -Name Enable-GovernancePimRole).Parameters['DurationMinutes']
        $mandatory = @($parameter.Attributes | Where-Object { $_ -is [System.Management.Automation.ParameterAttribute] } | ForEach-Object { $_.Mandatory })

        $mandatory | Should -Not -Contain $true

        foreach ($minutes in 0, 1441) {
            $parameters = $script:PimParameters.Clone()
            $parameters.DurationMinutes = $minutes

            { Enable-GovernancePimRole @parameters } | Should -Throw -ExpectedMessage '*DurationMinutes*'
        }

        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'sends the ticket information when it is given, with and without a duration' {
        Enable-GovernancePimRole @script:PimParameters -TicketNumber 'CHG-1' -TicketSystem 'ITSM' | Out-Null

        $script:Posted.Body.ticketInfo.ticketNumber | Should -Be 'CHG-1'
        $script:Posted.Body.ticketInfo.ticketSystem | Should -Be 'ITSM'
        $script:Posted.Body.Contains('scheduleInfo') | Should -BeTrue

        Enable-GovernancePimRole @script:NoDurationParameters -TicketNumber 'CHG-2' -TicketSystem 'ITSM' | Out-Null

        $script:Posted.Body.ticketInfo.ticketNumber | Should -Be 'CHG-2'
        $script:Posted.Body.Contains('scheduleInfo') | Should -BeFalse
    }

    It 'treats an existing assignment (RoleAssignmentExists) as success, with and without a duration' -ForEach @('with', 'without') {
        $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentExists' -Message 'The Role assignment already exists.'
        $parameters = if ($_ -eq 'with') { $script:PimParameters } else { $script:NoDurationParameters }

        $result = Enable-GovernancePimRole @parameters

        $result.AlreadyActive | Should -BeTrue
    }

    It 'explains the policy failure <Name> with the role and the parameter to change' -ForEach @(
        @{ Name = 'ExpirationRule'; Text = 'ExpirationRule: the maximum allowed duration is exceeded'; Expected = "*'Global Administrator'*ExpirationRule*Die angeforderte Dauer von 60 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig*Meldung des Tenants: error.code='RoleAssignmentRequestPolicyValidationFailed', error.message='ExpirationRule: the maximum allowed duration is exceeded'*-RoleActivationDurationMinutes verringern oder weglassen*" }
        @{ Name = 'MfaRule'; Text = 'MfaRule: multi-factor authentication is required'; Expected = "*'Global Administrator'*verlangt MFA*" }
        @{ Name = 'TicketingRule'; Text = 'TicketingRule: a ticket is required'; Expected = "*'Global Administrator'*TicketingRule*-RoleActivationTicketNumber*" }
    ) {
        $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message $Text

        { Enable-GovernancePimRole @script:PimParameters } | Should -Throw -ExpectedMessage $Expected
    }

    It 'explains a policy failure that has nothing to do with the duration just the same without a duration: <Name>' -ForEach @(
        @{ Name = 'MfaRule'; Text = 'MfaRule: multi-factor authentication is required'; Expected = "*'Global Administrator'*verlangt MFA*" }
        @{ Name = 'TicketingRule'; Text = 'TicketingRule: a ticket is required'; Expected = "*'Global Administrator'*TicketingRule*-RoleActivationTicketNumber*" }
        @{ Name = 'JustificationRule'; Text = 'JustificationRule: a justification is required'; Expected = "*'Global Administrator'*JustificationRule*-RoleActivationJustification*" }
    ) {
        $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message $Text

        $failure = $null

        try {
            Enable-GovernancePimRole @script:NoDurationParameters
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -BeLike $Expected
        $failure | Should -Not -BeLike 'Das Tenant verlangt*'
    }

    Context 'the tenant refuses a request without a duration (HTTP 400 about the duration)' {
        It 'stops with the message "Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben" and sends nothing again: <Name>' -ForEach @(
            @{ Name = 'ExpirationRule'; Code = 'RoleAssignmentRequestPolicyValidationFailed'; Text = 'The following policy rules failed: ["ExpirationRule"]' }
            @{ Name = 'scheduleInfo'; Code = 'InvalidRequest'; Text = 'The scheduleInfo property is required for the selfActivate action.' }
            @{ Name = 'expiration'; Code = 'InvalidRequest'; Text = 'The expiration of the request is missing.' }
            @{ Name = 'duration'; Code = 'RoleAssignmentRequestInvalid'; Text = 'An activation duration is required.' }
        ) {
            $script:PimFailure = New-TestGraphError -StatusCode 400 -Code $Code -Message $Text

            $failure = $null

            try {
                Enable-GovernancePimRole @script:NoDurationParameters
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike 'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. *'
            $failure | Should -BeLike "*Die PIM-Aktivierung der Rolle 'Global Administrator' wurde ohne eigene Dauer angefordert (kein scheduleInfo) und mit HTTP 400 abgelehnt: *"
            $failure.Contains("error.code='$Code', error.message='$Text'.") | Should -BeTrue
            $failure | Should -BeLike '*Das Skript rät keinen Wert und sendet den Request nicht erneut; die Rolle wurde nicht aktiviert.'
            $failure | Should -Not -Match '403|Forbidden|Insufficient privileges|Authorization_RequestDenied'
            Should -Invoke Invoke-Graph -Times 1 -Exactly
            $script:Posted.Body.Contains('scheduleInfo') | Should -BeFalse
        }

        It 'does not turn the same refusal into that message when the operator gave a duration: it is an ExpirationRule refusal of that duration' {
            $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'The following policy rules failed: ["ExpirationRule"]'
            $parameters = $script:PimParameters.Clone()
            $parameters.DurationMinutes = 600

            $failure = $null

            try {
                Enable-GovernancePimRole @parameters
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike '*(ExpirationRule): Die angeforderte Dauer von 600 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig*'
            $failure.Contains("error.code='RoleAssignmentRequestPolicyValidationFailed', error.message='The following policy rules failed: [""ExpirationRule""]'") | Should -BeTrue
            $failure | Should -Not -BeLike 'Das Tenant verlangt*'
            Should -Invoke Invoke-Graph -Times 1 -Exactly
            $script:Posted.Body.scheduleInfo.expiration.duration | Should -Be 'PT10H'
        }

        It 'counts only HTTP 400 as that refusal: the same text with HTTP <Status> is explained as an ordinary PIM failure' -ForEach @(
            @{ Status = 403 }
            @{ Status = 409 }
            @{ Status = 500 }
        ) {
            $script:PimFailure = New-TestGraphError -StatusCode $Status -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'ExpirationRule: no duration'

            $failure = $null

            try {
                Enable-GovernancePimRole @script:NoDurationParameters
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -Not -BeNullOrEmpty
            $failure | Should -Not -BeLike 'Das Tenant verlangt*'
        }

        It 'does not guess: no value is sent in a second request, whatever the tenant says' {
            $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'ExpirationRule'

            { Enable-GovernancePimRole @script:NoDurationParameters } | Should -Throw -ExpectedMessage 'Das Tenant verlangt eine Aktivierungsdauer*'

            Should -Invoke Invoke-Graph -Times 1 -Exactly
        }
    }

    It 'stops with a clear message when the activation waits for approval: <_>' -ForEach @('PendingApproval', 'PendingAdminDecision') {
        $script:PimResponse = [pscustomobject]@{ id = 'request-9'; status = $_ }

        { Enable-GovernancePimRole @script:PimParameters } |
            Should -Throw -ExpectedMessage "*'Global Administrator'*Genehmigung*request-9*"
    }

    It 'stops when the request is denied' {
        $script:PimResponse = [pscustomobject]@{ id = 'request-8'; status = 'Denied' }

        { Enable-GovernancePimRole @script:PimParameters } | Should -Throw -ExpectedMessage "*'Global Administrator'*nicht gewährt*Denied*"
    }

    It 'rejects an invalid principal ID or role definition ID before any call' {
        { Enable-GovernancePimRole -PrincipalId 'x' -RoleEntry $script:Entry -DurationMinutes 60 -Justification 'Test' } |
            Should -Throw -ExpectedMessage '*Principal-ID*'

        $badEntry = [pscustomobject]@{ RoleName = 'Global Administrator'; RoleDefinitionId = 'kaputt'; DirectoryScopeId = '/' }

        { Enable-GovernancePimRole -PrincipalId $script:PrincipalId -RoleEntry $badEntry -DurationMinutes 60 -Justification 'Test' } |
            Should -Throw -ExpectedMessage '*Rollendefinitions-ID*'

        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }
}

Describe 'Disable-GovernancePimRole' {
    BeforeEach {
        $script:Posted = $null
        $script:PimResponse = [pscustomobject]@{ id = 'request-2'; status = 'Revoked' }
        $script:PimFailure = $null
        Mock Invoke-Graph {
            $script:Posted = [pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body }

            if ($null -ne $script:PimFailure) {
                throw $script:PimFailure
            }

            $script:PimResponse
        }
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:GaName -RoleId $script:GaId)
        $script:PimParameters = @{
            PrincipalId   = $script:PrincipalId
            RoleEntry     = $script:Entry
            Justification = 'Test'
        }
    }

    It 'posts selfDeactivate for the role entry, without a schedule or ticket' {
        $result = Disable-GovernancePimRole @script:PimParameters

        $result.Status | Should -Be 'Revoked'
        $result.RequestId | Should -Be 'request-2'
        $script:Posted.Method | Should -Be 'POST'
        $script:Posted.Uri | Should -Be $script:RoleAssignmentRequestsEndpoint
        $script:Posted.Body.action | Should -Be 'selfDeactivate'
        $script:Posted.Body.principalId | Should -Be $script:PrincipalId
        $script:Posted.Body.roleDefinitionId | Should -Be $script:GaId
        $script:Posted.Body.directoryScopeId | Should -Be '/'
        $script:Posted.Body.justification | Should -Be 'Test'
        $script:Posted.Body.Contains('scheduleInfo') | Should -BeFalse
        $script:Posted.Body.Contains('ticketInfo') | Should -BeFalse
    }

    It 'accepts every status except a refusal: <_>' -ForEach @('Revoked', 'Provisioned', 'Granted', 'ScheduleCreated') {
        $script:PimResponse = [pscustomobject]@{ id = 'request-2'; status = $_ }

        (Disable-GovernancePimRole @script:PimParameters).Status | Should -Be $_
    }

    It 'stops when the deactivation is not carried out: <_>' -ForEach @('Denied', 'Failed', 'Canceled') {
        $script:PimResponse = [pscustomobject]@{ id = 'request-3'; status = $_ }

        { Disable-GovernancePimRole @script:PimParameters } |
            Should -Throw -ExpectedMessage "*Deaktivierung der Rolle 'Global Administrator' wurde nicht ausgeführt*$_*request-3*"
    }

    It 'explains a refusal within the first 5 minutes after the activation' {
        $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'ActiveDurationTooShort' -Message 'The Active duration is too short.'

        { Disable-GovernancePimRole @script:PimParameters } |
            Should -Throw -ExpectedMessage "*Deaktivierung der Rolle 'Global Administrator' abgelehnt (ActiveDurationTooShort)*frühestens 5 Minuten*unverändert aktiv*"
    }

    It 'names the role and the reason for every other failure' {
        $script:PimFailure = New-TestGraphError -StatusCode 400 -Code 'RoleAssignmentRequestPolicyValidationFailed' -Message 'MfaRule: multi-factor authentication is required'

        { Disable-GovernancePimRole @script:PimParameters } |
            Should -Throw -ExpectedMessage "*PIM-Deaktivierung der Rolle 'Global Administrator' ist fehlgeschlagen*verlangt MFA*"
    }

    It 'rejects an invalid principal ID or role definition ID before any call' {
        { Disable-GovernancePimRole -PrincipalId 'x' -RoleEntry $script:Entry -Justification 'Test' } |
            Should -Throw -ExpectedMessage '*Principal-ID*Deaktivierung*'

        $badEntry = [pscustomobject]@{ RoleName = 'Global Administrator'; RoleDefinitionId = 'kaputt'; DirectoryScopeId = '/' }

        { Disable-GovernancePimRole -PrincipalId $script:PrincipalId -RoleEntry $badEntry -Justification 'Test' } |
            Should -Throw -ExpectedMessage '*Rollendefinitions-ID*Deaktivierung*'

        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }
}

Describe 'Wait-GovernanceRoleActivation' {
    BeforeEach {
        Mock Write-Log {}
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        $script:ReadCount = 0
        $script:AppearsAtRead = 1
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)
        $script:Visible = @(
            $script:Entry
            ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(3)))
            ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:GaName -RoleId $script:GaId)
        )
        Mock Get-GovernanceRoleInstance {
            $script:ReadCount++

            if ($script:ReadCount -ge $script:AppearsAtRead) {
                $script:Visible
            }
        }
    }

    It 'returns all active entries of the role and no entry of another role' {
        $result = @(Wait-GovernanceRoleActivation -RoleEntry $script:Entry -TimeoutSeconds 30)

        $result.Count | Should -Be 2
        $result.RoleDefinitionId | Should -Not -Contain $script:GaId
        $script:Sleeps.Count | Should -Be 0
    }

    It 'returns exactly one entry when the role query emits a scalar' {
        $script:Visible = $script:Entry

        $result = @(Wait-GovernanceRoleActivation -RoleEntry $script:Entry -TimeoutSeconds 30)

        $result.Count | Should -Be 1
        $result[0] | Should -Be $script:Entry
    }

    It 'waits with a growing delay until the role is visible' {
        $script:AppearsAtRead = 3

        Wait-GovernanceRoleActivation -RoleEntry $script:Entry -TimeoutSeconds 60 | Out-Null

        $script:ReadCount | Should -Be 3
        $script:Sleeps | Should -Be @(2, 4)
    }

    It 'stops with a timeout message when the role never appears' {
        $script:AppearsAtRead = 1000

        { Wait-GovernanceRoleActivation -RoleEntry $script:Entry -TimeoutSeconds 0 } |
            Should -Throw -ExpectedMessage "*Zeitüberschreitung*'Tenant Governance Administrator'*"
    }
}

Describe 'Wait-GovernanceRoleDeactivation' {
    BeforeEach {
        Mock Write-Log {}
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        $script:ReadCount = 0
        $script:GoneAtRead = 1
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)
        $script:Other = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:GaName -RoleId $script:GaId)
        Mock Get-GovernanceRoleInstance {
            $script:ReadCount++

            # Eine andere Rolle bleibt aktiv; nur die Zuweisungen der Rolle selbst verschwinden.
            if ($script:ReadCount -lt $script:GoneAtRead) {
                $script:Entry
            }

            $script:Other
        }
    }

    It 'returns at once when no assignment of the role is left, whatever other roles are still active' {
        Wait-GovernanceRoleDeactivation -RoleEntry $script:Entry -TimeoutSeconds 30

        $script:ReadCount | Should -Be 1
        $script:Sleeps.Count | Should -Be 0
    }

    It 'waits with a growing delay until the assignment is gone' {
        $script:GoneAtRead = 3

        Wait-GovernanceRoleDeactivation -RoleEntry $script:Entry -TimeoutSeconds 60

        $script:ReadCount | Should -Be 3
        $script:Sleeps | Should -Be @(2, 4)
    }

    It 'stops with a timeout message when the assignment never disappears and says that nothing was activated' {
        $script:GoneAtRead = 1000

        { Wait-GovernanceRoleDeactivation -RoleEntry $script:Entry -TimeoutSeconds 0 } |
            Should -Throw -ExpectedMessage "*Zeitüberschreitung nach der PIM-Deaktivierung*'Tenant Governance Administrator'*noch als aktive Rollenzuweisung sichtbar*Es wurde nicht neu aktiviert*"
    }
}

Describe 'Invoke-GovernanceRoleRenewal' {
    BeforeEach {
        $script:Steps = [System.Collections.Generic.List[string]]::new()
        $script:EnableFailure = $null
        $script:DisableFailure = $null
        Mock Write-Log {}
        Mock Disable-GovernancePimRole {
            $script:Steps.Add("deactivate $($PrincipalId) $($RoleEntry.RoleDefinitionId) $Justification")

            if ($null -ne $script:DisableFailure) {
                throw $script:DisableFailure
            }

            [pscustomobject]@{ RequestId = 'r1'; Status = 'Revoked' }
        }
        Mock Wait-GovernanceRoleDeactivation { $script:Steps.Add("gone $TimeoutSeconds") }
        Mock Enable-GovernancePimRole {
            # Unter Pester enthält $PSBoundParameters im Mock nicht die Parameter des Aufrufs; ohne Angabe ist $DurationMinutes 0.
            $durationText = if ($DurationMinutes -gt 0) { "$DurationMinutes" } else { 'none' }
            $script:Steps.Add("activate $durationText '$Justification' '$TicketNumber' '$TicketSystem'")

            if ($null -ne $script:EnableFailure) {
                throw $script:EnableFailure
            }

            [pscustomobject]@{ RequestId = 'r2'; Status = 'Provisioned'; AlreadyActive = $false }
        }
        $script:Renewed = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Start ([datetime]::UtcNow) -End ([datetime]::UtcNow.AddHours(8)))
        Mock Wait-GovernanceRoleActivation {
            $script:Steps.Add("visible $TimeoutSeconds")
            $script:Renewed
        }
        $script:Entry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)
        $script:RenewalParameters = @{
            PrincipalId     = $script:PrincipalId
            RoleEntry       = $script:Entry
            TenantFqdn      = 'member.example.com'
            DurationMinutes = 480
            Justification   = 'CID-2606'
            TicketNumber    = 'CHG-1'
            TicketSystem    = 'ITSM'
            TimeoutSeconds  = 45
        }
    }

    It 'deactivates, waits until the role is gone, activates with the duration, the justification and the ticket values, and waits for the new assignment' {
        $result = @(Invoke-GovernanceRoleRenewal @script:RenewalParameters)

        $script:Steps | Should -Be @(
            "deactivate $script:PrincipalId $script:TgaId CID-2606"
            'gone 45'
            "activate 480 'CID-2606' 'CHG-1' 'ITSM'"
            'visible 45'
        )
        $result.Count | Should -Be 1
        $result[0] | Should -Be $script:Renewed
    }

    It 'activates without a duration of its own when none is given: the tenant decides' {
        $parameters = $script:RenewalParameters.Clone()
        $parameters.Remove('DurationMinutes')

        $result = @(Invoke-GovernanceRoleRenewal @parameters)

        $script:Steps | Should -Be @(
            "deactivate $script:PrincipalId $script:TgaId CID-2606"
            'gone 45'
            "activate none 'CID-2606' 'CHG-1' 'ITSM'"
            'visible 45'
        )
        $result[0] | Should -Be $script:Renewed
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like "*deaktiviert. Aktiviere sie über PIM ohne eigene Dauer (der Tenant legt sie fest)..." }
    }

    It 'normalizes <Count> renewed active assignment(s) without changing their values' -ForEach @(
        @{ Count = 0 }
        @{ Count = 1 }
        @{ Count = 3 }
    ) {
        $script:RenewedAssignments = @(
            for ($index = 0; $index -lt $Count; $index++) {
                [pscustomobject]@{ Index = $index; EndUtc = [datetime]::UtcNow.AddHours($index + 1) }
            }
        )
        Mock Wait-GovernanceRoleActivation {
            $script:Steps.Add("visible $TimeoutSeconds")

            foreach ($assignment in $script:RenewedAssignments) {
                $assignment
            }
        }

        $result = @(Invoke-GovernanceRoleRenewal @script:RenewalParameters)
        $expectedIndexes = if ($Count -eq 0) { @() } else { @(0..($Count - 1)) }

        $result.Count | Should -Be $Count

        if ($Count -gt 0) {
            @($result | ForEach-Object { $_.Index }) | Should -Be $expectedIndexes
        }
    }

    It 'says how long it activates when a duration is given' {
        Invoke-GovernanceRoleRenewal @script:RenewalParameters | Out-Null

        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like "*deaktiviert. Aktiviere sie über PIM für 480 Minuten..." }
    }

    It 'stops after a failed deactivation and never activates' {
        $script:DisableFailure = 'Die PIM-Deaktivierung der Rolle ist fehlgeschlagen: abgelehnt'

        { Invoke-GovernanceRoleRenewal @script:RenewalParameters } | Should -Throw -ExpectedMessage '*Deaktivierung*fehlgeschlagen: abgelehnt*'

        Should -Invoke Enable-GovernancePimRole -Times 0 -Exactly
        Should -Invoke Wait-GovernanceRoleDeactivation -Times 0 -Exactly
    }

    It 'does not activate when the deactivation does not become visible' {
        Mock Wait-GovernanceRoleDeactivation { throw 'Zeitüberschreitung nach der PIM-Deaktivierung' }

        { Invoke-GovernanceRoleRenewal @script:RenewalParameters } | Should -Throw -ExpectedMessage '*Zeitüberschreitung nach der PIM-Deaktivierung*'

        Should -Invoke Enable-GovernancePimRole -Times 0 -Exactly
    }

    It 'reports a deactivated role when the re-activation fails: <Name>' -ForEach @(
        @{ Name = 'policy refusal'; Failure = 'Die PIM-Aktivierung der Rolle ''Tenant Governance Administrator'' wurde abgelehnt (ExpirationRule): Dauer zu lang.'; Expected = "*ExpirationRule*" }
        @{ Name = 'approval needed'; Failure = 'Die PIM-Aktivierung der Rolle erfordert eine Genehmigung (Status: PendingApproval)'; Expected = '*Genehmigung*PendingApproval*' }
        @{ Name = 'the tenant requires a duration'; Failure = 'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. Die PIM-Aktivierung wurde abgelehnt.'; Expected = '*scheiterte aber: Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. Die PIM-Aktivierung wurde abgelehnt.*' }
    ) {
        $script:EnableFailure = $Failure

        $message = $null

        try {
            Invoke-GovernanceRoleRenewal @script:RenewalParameters
        }
        catch {
            $message = $_.Exception.Message
        }

        $message | Should -BeLike 'Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle ''Tenant Governance Administrator'' in ''member.example.com'' wurde deaktiviert*'
        $message | Should -BeLike $Expected
        $message | Should -BeLike '*Die Rolle ist jetzt nicht mehr aktiv*neu aktiviert werden*Der Tenant wird nicht weiterverarbeitet*'
        Should -Invoke Wait-GovernanceRoleActivation -Times 0 -Exactly
    }
}

Describe 'Test-GovernanceAccess' {
    BeforeEach {
        $script:ActiveSession = $null
        $script:Requested = [System.Collections.Generic.List[string]]::new()
        $script:GraphOutcome = $null
        Mock Invoke-Graph {
            $script:Requested.Add($Uri)

            if ($null -ne $script:GraphOutcome) {
                throw $script:GraphOutcome
            }

            [pscustomobject]@{ value = @() }
        }
    }

    It 'reads the settings of the Master with one call' {
        $script:Session = New-TestSession -Kind Master

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Test-GovernanceAccess -Session $script:Session }

        $result.Success | Should -BeTrue
        $result.StatusCode | Should -Be 200
        $script:Requested | Should -Be @($script:SettingsEndpoint)
    }

    It 'uses the policy template endpoint for TemplateManagement in the Master' {
        $script:Session = New-TestSession -Kind Master
        $script:Session.Claims = New-TestClaims -TenantId $script:MasterId -Scopes @(
            'TenantGovernance-PolicyTemplate.Read.All'
        ) -Wids @($script:TgaId)

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
            Test-GovernanceAccess -Session $script:Session -Capability TemplateManagement
        }

        $result.Success | Should -BeTrue
        $result.RequiredScope | Should -BeExactly 'TenantGovernance-PolicyTemplate.Read.All'
        $script:Requested | Should -Be @($script:PolicyTemplatesEndpoint)
        $script:Requested | Should -Not -Match '/settings'
    }

    It 'uses the relationship endpoint for RelationshipRead in the Master' {
        $script:Session = New-TestSession -Kind Master
        $script:Session.Claims = New-TestClaims -TenantId $script:MasterId -Scopes @(
            'TenantGovernance-Relationship.Read.All'
        ) -Wids @($script:TgaId)

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
            Test-GovernanceAccess -Session $script:Session -Capability RelationshipRead
        }

        $result.Success | Should -BeTrue
        $result.RequiredScope | Should -BeExactly 'TenantGovernance-Relationship.Read.All'
        $script:Requested | Should -Be @($script:RelationshipsEndpoint)
        $script:Requested | Should -Not -Match '/settings'
    }

    It 'reads the invitations of the own tenant for a Member with one call' {
        $script:Session = New-TestSession -Kind Member

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Test-GovernanceAccess -Session $script:Session }

        $result.Success | Should -BeTrue
        $expected = $script:InvitationsEndpoint + '?$filter=' + [uri]::EscapeDataString("governedTenantId eq '$script:MemberId'")
        $script:Requested | Should -Be @($expected)
    }

    It 'uses only the request collection for RequestAcceptance with TGA and the request scope' {
        $script:Session = New-TestSession -Kind Member
        $script:Session.Claims = New-TestClaims -TenantId $script:MemberId -Scopes @('TenantGovernance-Request.ReadWrite.All') -Wids @($script:TgaId)

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
            Test-GovernanceAccess -Session $script:Session -Capability RequestAcceptance
        }

        $expected = $script:RequestsEndpoint + '?$filter=' + [uri]::EscapeDataString("governedTenantId eq '$script:MemberId'")
        $result.Success | Should -BeTrue
        $result.Capability | Should -BeExactly 'RequestAcceptance'
        $result.Method | Should -BeExactly 'GET'
        $result.RequiredScope | Should -BeExactly 'TenantGovernance-Request.ReadWrite.All'
        $result.SupportedRoles | Should -Be @($script:TgaName, $script:GaName)
        $result.SupportedRoles | Should -Not -Contain $script:RaName
        $script:Requested | Should -Be @($expected)
        $script:Requested | Should -Not -Match 'governanceInvitations|governanceRelationships'
    }

    It 'uses the relationship collection only for RelationshipManagement' {
        $script:Session = New-TestSession -Kind Member
        $script:Session.Claims = New-TestClaims -TenantId $script:MemberId -Scopes @($script:TerminationScope) -Wids @($script:RaId)

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
            Test-GovernanceAccess -Session $script:Session -Capability RelationshipManagement
        }

        $expected = $script:RelationshipsEndpoint + '?$filter=' + [uri]::EscapeDataString("governedTenantId eq '$script:MemberId'")
        $result.Success | Should -BeTrue
        $result.RequiredScope | Should -BeExactly $script:TerminationScope
        $result.SupportedRoles | Should -Be @($script:RaName, $script:GaName)
        $script:Requested | Should -Be @($expected)
        $script:Requested | Should -Not -Match 'governanceRequests|governanceInvitations'
    }

    It 'does not send RequestAcceptance access validation without TenantGovernance-Request.ReadWrite.All' {
        $script:Session = New-TestSession -Kind Member
        $script:Session.Claims = New-TestClaims -TenantId $script:MemberId -Scopes @('TenantGovernance-Invitation.ReadWrite.All') -Wids @($script:TgaId)

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock {
            Test-GovernanceAccess -Session $script:Session -Capability RequestAcceptance
        }

        $result.Success | Should -BeFalse
        $result.StatusCode | Should -Be 0
        $result.Message | Should -Match 'TenantGovernance-Request\.ReadWrite\.All'
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'reports HTTP 403 with the hint instead of throwing: <_>' -ForEach @('Master', 'Member') {
        $script:Session = New-TestSession -Kind $_
        $script:GraphOutcome = New-TestGraphError -StatusCode 403

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Test-GovernanceAccess -Session $script:Session }

        $result.Success | Should -BeFalse
        $result.StatusCode | Should -Be 403
        $result.Message | Should -Match 'HTTP 403.*Claim wids'
    }

    It 'reports another HTTP status as it is' {
        $script:Session = New-TestSession -Kind Master
        $script:GraphOutcome = New-TestGraphError -StatusCode 500 -Code 'InternalServerError' -Message 'Kaputt'

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Test-GovernanceAccess -Session $script:Session }

        $result.StatusCode | Should -Be 500
        $result.Message | Should -Match 'Kaputt'
    }

    It 'reports a failure without HTTP response (for example an open circuit breaker) with status 0' {
        $script:Session = New-TestSession -Kind Master
        $script:GraphOutcome = [System.Management.Automation.ErrorRecord]::new(
            [System.InvalidOperationException]::new('Der Schutzschalter ist geöffnet.'),
            'CircuitOpen',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null
        )

        $result = Use-GovernanceSession -Session $script:Session -ScriptBlock { Test-GovernanceAccess -Session $script:Session }

        $result.Success | Should -BeFalse
        $result.StatusCode | Should -Be 0
        $result.Message | Should -Match 'Schutzschalter'
    }

    It 'requires the session of the tenant to be active and sends nothing otherwise' {
        { Test-GovernanceAccess -Session (New-TestSession -Kind Master) } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'

        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }
}

Describe 'Update-GovernanceSessionToken' {
    BeforeEach {
        $script:ActiveSession = $null
        Mock Write-Log {}
        $script:RoleEntry = ConvertTo-ScheduleRoleEntry -Instance (New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId)
    }

    It 'signs in again with a new client, checks the token and then hands it to the engine' {
        $token = New-SignInToken -Wids @($script:TgaId)
        $engine = New-FakeEngine -Token $token -EntryTenantId $script:MemberId
        $session = New-ConnectedSession -Kind Member -Engine $engine

        Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry

        $session.SignInCount | Should -Be 2
        $session.Claims.Wids | Should -Contain $script:TgaId
        $engine.Msal.Calls.Count | Should -Be 1
        $engine.Msal.Calls[0].RedirectUri | Should -BeExactly 'http://localhost'
        $engine.Msal.Calls[0].LoginHint | Should -BeExactly 'admin@member.example.com'
        $engine.Stored.Count | Should -Be 1
        $engine.Stored[0].TenantId | Should -Be $script:MemberId
        $engine.Stored[0].Scope | Should -Be 'https://graph.microsoft.com/.default'
        $engine.Stored[0].Entry.Token | Should -Be $token
        $session.Claims.ObjectId | Should -BeExactly '00000000-0000-0000-0000-0000000000aa'
        $session.Claims.PreferredUsername | Should -BeExactly 'admin@member.example.com'
        $session.Claims.ClientAppId | Should -BeExactly '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq "Signed in as admin@member.example.com in $script:MemberId" }
    }

    It 'rejects a second token with different safe object or client identity metadata' -ForEach @(
        @{ ObjectId = '00000000-0000-0000-0000-0000000000bb'; ClientAppId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'; Expected = '*Benutzerobjekt-ID*' }
        @{ ObjectId = '00000000-0000-0000-0000-0000000000aa'; ClientAppId = '00000000-0000-0000-0000-0000000000cc'; Expected = '*Clientanwendung*' }
    ) {
        $token = New-SignInToken -Wids @($script:TgaId) -ObjectId $ObjectId -ClientAppId $ClientAppId
        $engine = New-FakeEngine -Token $token -EntryTenantId $script:MemberId
        $session = New-ConnectedSession -Kind Member -Engine $engine

        {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry
        } | Should -Throw -ExpectedMessage $Expected

        $engine.Stored.Count | Should -Be 0
    }

    It 'stores the token under the session tenant when the engine entry names none' {
        $engine = New-FakeEngine -Token (New-SignInToken -Wids @($script:TgaId)) -EntryTenantId ''
        $session = New-ConnectedSession -Kind Member -Engine $engine

        Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry

        $engine.Stored[0].TenantId | Should -Be $script:MemberId
    }

    It 'says that the held token lacks the role in the claim wids when it is called without -AfterRenewal' {
        $engine = New-FakeEngine -Token (New-SignInToken -Wids @($script:TgaId)) -EntryTenantId $script:MemberId
        $session = New-ConnectedSession -Kind Member -Engine $engine

        Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry

        $expected = "Das gehaltene Token für 'member.example.com' enthält die Rolle 'Tenant Governance Administrator' nicht (Claim wids). Zweite Anmeldung: Bitte im Browser mit demselben Konto 'admin@member.example.com' anmelden und die Anmeldung vollständig abschließen."
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq $expected }
    }

    It 'names the renewal as the reason with -AfterRenewal, although the held token still carries the role, and checks the same things' {
        $token = New-SignInToken -Wids @($script:TgaId)
        $engine = New-FakeEngine -Token $token -EntryTenantId $script:MemberId
        $session = New-ConnectedSession -Kind Member -Engine $engine -Wids @($script:TgaId)

        Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -AfterRenewal

        $session.SignInCount | Should -Be 2
        $engine.Stored.Count | Should -Be 1
        $engine.Stored[0].Entry.Token | Should -Be $token
        $expected = "Die Rolle 'Tenant Governance Administrator' in 'member.example.com' wurde erneuert; das gehaltene Token stammt aus der alten Aktivierung. Zweite Anmeldung: Bitte im Browser mit demselben Konto 'admin@member.example.com' anmelden und die Anmeldung vollständig abschließen."
        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq $expected }
        Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like '*enthält die Rolle*nicht (Claim wids)*' }
    }

    It 'requires the role in the claim wids and the same account after a renewal as well' {
        $other = New-FakeEngine -Token (New-SignInToken -Account 'other@member.example.com' -Wids @($script:TgaId))
        $session = New-ConnectedSession -Kind Member -Engine $other -Wids @($script:TgaId)

        { Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -AfterRenewal } |
            Should -Throw -ExpectedMessage "*als 'other@member.example.com'*dasselbe Konto 'admin@member.example.com'*"

        $withoutRole = New-FakeEngine -Token (New-SignInToken -Wids @($script:GaId))
        $session = New-ConnectedSession -Kind Member -Engine $withoutRole -Wids @($script:TgaId)

        { Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -AfterRenewal } |
            Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' fehlt auch nach der zweiten Anmeldung*"

        $other.Stored.Count | Should -Be 0
        $withoutRole.Stored.Count | Should -Be 0
    }

    It 'stops and stores nothing when the second sign-in is with another account' {
        $engine = New-FakeEngine -Token (New-SignInToken -Account 'other@member.example.com' -Wids @($script:TgaId))
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $heldClaims = $session.Claims

        { Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry } |
            Should -Throw -ExpectedMessage "*als 'other@member.example.com'*dasselbe Konto 'admin@member.example.com'*"

        $engine.Stored.Count | Should -Be 0
        $session.Claims | Should -Be $heldClaims
        $session.Account | Should -Be 'admin@member.example.com'
    }

    It 'stops and stores nothing when the second sign-in ends in another tenant' {
        $engine = New-FakeEngine -Token (New-SignInToken -TenantId '00000000-0000-0000-0000-0000000000c3' -Wids @($script:TgaId))
        $session = New-ConnectedSession -Kind Member -Engine $engine

        { Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry } |
            Should -Throw -ExpectedMessage '*erwartet wird member.example.com*'

        $engine.Stored.Count | Should -Be 0
    }

    It 'stops and stores nothing when the role is still missing in the new token' {
        $engine = New-FakeEngine -Token (New-SignInToken -Wids @($script:GaId))
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $heldClaims = $session.Claims

        { Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry } |
            Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' fehlt auch nach der zweiten Anmeldung*"

        $engine.Stored.Count | Should -Be 0
        $session.Claims | Should -Be $heldClaims
    }

    It 'stops with the sign-in message when no token comes back' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine

        { Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry } |
            Should -Throw -ExpectedMessage '*zweite Anmeldung*nicht abgeschlossen*'

        Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
            $Level -eq 'WARN' -and $Message -eq 'Sign-in did not complete for member.example.com'
        }
        $engine.Stored.Count | Should -Be 0
    }

    It 'treats a cancelled sign-in as not completed and keeps tokens out of the error text' {
        $script:Jwt = New-SignInToken
        $engine = New-FakeEngine
        $engine.Msal | Add-Member -MemberType ScriptMethod -Name AcquireInteractiveAsync -Force -Value {
            param($TenantId, $Scopes, $ClientId, $RedirectUri, $LoginHint, $CancellationToken)

            throw "authentication_canceled Bearer $script:Jwt"
        }
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $failure = $null

        try {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match 'nicht abgeschlossen.*authentication_canceled'
        $failure | Should -Not -Match ([regex]::Escape($script:Jwt))
        $engine.Stored.Count | Should -Be 0
    }

    It 'continues immediately when the first post-activation token already contains wids' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $session.RoleActivationId = 'activation-01'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        Mock Request-EngineToken {
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token-1' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:TgaId)
            }
        }
        Mock Read-GovernanceRolePropagationDecision { throw 'No retry prompt expected' }

        $result = Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})

        $result.RolePropagationAttempts | Should -Be 1
        $engine.Stored.Count | Should -Be 1
        Should -Invoke Request-EngineToken -Times 1 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 0 -Exactly
    }

    It 'reissues the token with the same account and tenant when wids appears on the second attempt' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $session.RoleActivationId = 'activation-02'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $script:PropagationTokens = [System.Collections.Generic.Queue[object]]::new()
        $script:PropagationTokens.Enqueue(
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token-1' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        )
        $script:PropagationTokens.Enqueue(
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token-2' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:TgaId)
            }
        )
        Mock Request-EngineToken {
            $script:PropagationTokens.Dequeue()
        }
        Mock Read-GovernanceRolePropagationDecision { 'Retry' }
        Mock Start-Sleep {}

        $result = Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})

        $result.RolePropagationAttempts | Should -Be 2
        $session.SignInCount | Should -Be 3
        $session.Claims.Wids | Should -Contain $script:TgaId
        $engine.Stored.Count | Should -Be 1
        Should -Invoke Request-EngineToken -Times 2 -Exactly -ParameterFilter {
            $TenantId -eq $script:MemberId -and $LoginHint -eq $session.Account
        }
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 1 -Exactly
        Should -Invoke Start-Sleep -Times 0 -Exactly
    }

    It 'succeeds when wids appears on the third and final post-activation token' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $session.RoleActivationId = 'activation-03'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $script:PropagationAttempt = 0
        Mock Request-EngineToken {
            $script:PropagationAttempt++
            $wids = if ($script:PropagationAttempt -lt 3) { @($script:GaId) } else { @($script:TgaId) }
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = "safe-test-token-$script:PropagationAttempt" }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids $wids
            }
        }
        Mock Read-GovernanceRolePropagationDecision { 'Retry' }
        Mock Start-Sleep {}

        $result = Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})

        $result.RolePropagationAttempts | Should -Be 3
        $result.MaximumRolePropagationAttempts | Should -Be 3
        Should -Invoke Request-EngineToken -Times 3 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 2 -Exactly
        $engine.Stored.Count | Should -Be 1
    }

    It 'waits ten seconds for W and retries without a delay for R' {
        $session = New-ConnectedSession -Kind Member -Engine (New-FakeEngine)
        $session.RoleActivationId = 'activation-04'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $script:PropagationAttempt = 0
        Mock Request-EngineToken {
            $script:PropagationAttempt++
            $wids = if ($script:PropagationAttempt -eq 1) { @($script:GaId) } else { @($script:TgaId) }
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = "safe-test-token-$script:PropagationAttempt" }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids $wids
            }
        }
        Mock Read-GovernanceRolePropagationDecision { 'Wait' }
        Mock Start-Sleep {}

        $null = Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})

        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 10 }
    }

    It 'rejects an account change that occurs on the second propagation attempt' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $session.RoleActivationId = 'activation-account-retry'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $script:PropagationTokens = [System.Collections.Generic.Queue[object]]::new()
        $script:PropagationTokens.Enqueue(
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token-1' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        )
        $script:PropagationTokens.Enqueue(
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token-2' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account 'other@member.example.com' -Scopes $session.RequiredScopes -Wids @($script:TgaId)
            }
        )
        Mock Request-EngineToken { $script:PropagationTokens.Dequeue() }
        Mock Read-GovernanceRolePropagationDecision { 'Retry' }

        {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})
        } | Should -Throw -ExpectedMessage "*dasselbe Konto 'admin@member.example.com'*"

        Should -Invoke Request-EngineToken -Times 2 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 1 -Exactly
        $engine.Stored.Count | Should -Be 0
    }

    It 'rejects a tenant change that occurs on the second propagation attempt' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $session.RoleActivationId = 'activation-tenant-retry'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $script:PropagationTokens = [System.Collections.Generic.Queue[object]]::new()
        $script:PropagationTokens.Enqueue(
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token-1' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        )
        $script:PropagationTokens.Enqueue(
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = '00000000-0000-0000-0000-0000000000c3'; Token = 'safe-test-token-2' }
                Claims = New-TestClaims -TenantId '00000000-0000-0000-0000-0000000000c3' -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:TgaId)
            }
        )
        Mock Request-EngineToken { $script:PropagationTokens.Dequeue() }
        Mock Read-GovernanceRolePropagationDecision { 'Retry' }

        {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})
        } | Should -Throw -ExpectedMessage "*erwartet wird member.example.com*"

        Should -Invoke Request-EngineToken -Times 2 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 1 -Exactly
        $engine.Stored.Count | Should -Be 0
    }

    It 'aborts only the current propagation flow with a structured nontechnical pending reason' {
        $session = New-ConnectedSession -Kind Member -Engine (New-FakeEngine)
        $session.RoleActivationId = 'activation-05'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        Mock Request-EngineToken {
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        }
        Mock Read-GovernanceRolePropagationDecision { 'Abort' }
        $caught = $null

        try {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})
        }
        catch {
            $caught = $_
        }

        $caught | Should -Not -BeNullOrEmpty
        [bool] $caught.Exception.Data['GovernanceRolePropagationPending'] | Should -BeTrue
        [string] $caught.Exception.Data['GovernanceReason'] | Should -BeExactly 'RolePropagationPending'
        Should -Invoke Request-EngineToken -Times 1 -Exactly
        $session.Engine.Stored.Count | Should -Be 0
    }

    It 'fails after all three post-activation tokens omit wids and preserves safe diagnostics without token contents' {
        $engine = New-FakeEngine
        $session = New-ConnectedSession -Kind Member -Engine $engine
        $session.RoleActivationId = 'activation-06'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $script:PropagationSecret = 'top-secret-access-token'
        Mock Request-EngineToken {
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = $script:PropagationSecret }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        }
        Mock Read-GovernanceRolePropagationDecision { 'Retry' }
        $caught = $null

        try {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})
        }
        catch {
            $caught = $_
        }

        $caught | Should -Not -BeNullOrEmpty
        [bool] $caught.Exception.Data['GovernanceRolePropagationPending'] | Should -BeFalse
        $metadata = $caught.Exception.Data['GovernanceTokenMetadata']
        $metadata.RefreshAttempt | Should -Be 3
        $metadata.MaximumRefreshAttempts | Should -Be 3
        $metadata.PimActivationId | Should -BeExactly 'activation-06'
        $metadata.PimActivationStatus | Should -BeExactly 'Provisioned'
        $metadata.ExpectedRoleWidsPresent | Should -BeFalse
        $metadata.TenantId | Should -BeExactly $script:MemberId
        $metadata.Account | Should -BeExactly $session.Account
        $metadata.ObjectId | Should -BeExactly '00000000-0000-0000-0000-0000000000aa'
        $metadata.IssuedAt | Should -Not -BeNullOrEmpty
        $metadata.Expires | Should -Not -BeNullOrEmpty
        ($metadata | ConvertTo-Json -Compress) | Should -Not -Match ([regex]::Escape($script:PropagationSecret))
        Should -Invoke Request-EngineToken -Times 3 -Exactly
        $engine.Stored.Count | Should -Be 0
    }

    It 'fails without a prompt or another token in a non-interactive direct run after the first missing wids' {
        $session = New-ConnectedSession -Kind Member -Engine (New-FakeEngine)
        $session.RoleActivationId = 'activation-07'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        Mock Test-InteractiveHost { $false }
        Mock Request-EngineToken {
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        }
        Mock Read-GovernanceRolePropagationDecision { throw 'Non-interactive execution must not prompt' }
        $caught = $null

        try {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry
        }
        catch {
            $caught = $_
        }

        [bool] $caught.Exception.Data['GovernanceRolePropagationPending'] | Should -BeFalse
        $caught.Exception.Message | Should -Match 'fehl.*zweiten Anmeldung.*wids'
        Should -Invoke Request-EngineToken -Times 1 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 0 -Exactly
    }

    It 'rejects <Case> before any propagation prompt' -ForEach @(
        @{ Case = 'wrong tenant'; NewTenantId = '00000000-0000-0000-0000-0000000000c3'; NewAccount = 'admin@member.example.com'; NewScopes = $null }
        @{ Case = 'wrong account'; NewTenantId = $script:MemberId; NewAccount = 'other@member.example.com'; NewScopes = $null }
        @{ Case = 'missing scopes'; NewTenantId = $script:MemberId; NewAccount = 'admin@member.example.com'; NewScopes = @('User.Read') }
    ) {
        $session = New-ConnectedSession -Kind Member -Engine (New-FakeEngine)
        $session.RoleActivationId = 'activation-08'
        $session.RoleActivationStatus = 'Provisioned'
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = [DateTime]::UtcNow.AddHours(2)
        $tokenScopes = if ($null -eq $NewScopes) { $session.RequiredScopes } else { $NewScopes }
        Mock Request-EngineToken {
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token' }
                Claims = New-TestClaims -TenantId $NewTenantId -Account $NewAccount -Scopes $tokenScopes -Wids @($script:TgaId)
            }
        }
        Mock Read-GovernanceRolePropagationDecision { throw 'Identity failures must not prompt' }

        {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})
        } | Should -Throw

        Should -Invoke Request-EngineToken -Times 1 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 0 -Exactly
    }

    It 'does not retry when the PIM activation is <Case>' -ForEach @(
        @{ Case = 'expired'; Status = 'Provisioned'; EndUtc = [DateTime]::UtcNow.AddMinutes(-1) }
        @{ Case = 'not Provisioned'; Status = 'PendingApproval'; EndUtc = [DateTime]::UtcNow.AddHours(1) }
    ) {
        $session = New-ConnectedSession -Kind Member -Engine (New-FakeEngine)
        $session.RoleActivationId = 'activation-ineligible'
        $session.RoleActivationStatus = $Status
        $session.RoleActivationRoleDefinitionId = $script:TgaId
        $session.RoleActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-2)
        $session.RoleActivationEndUtc = $EndUtc
        Mock Request-EngineToken {
            [pscustomobject]@{
                Entry  = [pscustomobject]@{ TenantId = $script:MemberId; Token = 'safe-test-token' }
                Claims = New-TestClaims -TenantId $script:MemberId -Account $session.Account -Scopes $session.RequiredScopes -Wids @($script:GaId)
            }
        }
        Mock Read-GovernanceRolePropagationDecision { throw 'Ineligible activation must not prompt' }

        {
            Update-GovernanceSessionToken -Session $session -RoleEntry $script:RoleEntry -HostUi ([pscustomobject]@{})
        } | Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' fehlt auch nach der zweiten Anmeldung*"

        Should -Invoke Request-EngineToken -Times 1 -Exactly
        Should -Invoke Read-GovernanceRolePropagationDecision -Times 0 -Exactly
    }
}

Describe 'Assert-SessionLifetime' {
    It 'passes with an hour left and reports the limit' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddMinutes(60))

        $result = Assert-SessionLifetime -Session $session

        $result.RemainingMinutes | Should -BeIn @(59, 60)
        $result.LimitedBy | Should -Be 'Token'
    }

    It 'stops a Member with less than 15 minutes left in the token' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddMinutes(10))

        { Assert-SessionLifetime -Session $session } |
            Should -Throw -ExpectedMessage "*Restlaufzeit*Member 'member.example.com'*nur * Minuten*mindestens 15*durch: Token*nicht erneuert*"
    }

    It 'stops a Master as well' {
        $session = New-ConnectedSession -Kind Master -Expires ([datetime]::UtcNow.AddMinutes(10))

        { Assert-SessionLifetime -Session $session } | Should -Throw -ExpectedMessage "*Master 'master.example.com'*mindestens 15*"
    }

    It 'counts from the expiry (exp), not from exp minus iat: a token issued long ago that ends soon is too short' {
        $session = New-ConnectedSession -Kind Member -IssuedAt ([datetime]::UtcNow.AddHours(-23)) -Expires ([datetime]::UtcNow.AddMinutes(5))

        { Assert-SessionLifetime -Session $session } | Should -Throw -ExpectedMessage '*mindestens 15*'
    }

    It 'does not care how old the token is when enough time remains' {
        $session = New-ConnectedSession -Kind Member -IssuedAt ([datetime]::UtcNow.AddHours(-10)) -Expires ([datetime]::UtcNow.AddHours(2))

        { Assert-SessionLifetime -Session $session } | Should -Not -Throw
    }

    It 'accepts 15 minutes and a little more' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddMinutes(15).AddSeconds(40))

        { Assert-SessionLifetime -Session $session } | Should -Not -Throw
    }

    It 'is limited by the role end when it comes before the token end' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddHours(2))
        $session.RoleEndUtc = [datetime]::UtcNow.AddMinutes(40)

        $result = Assert-SessionLifetime -Session $session

        $result.LimitedBy | Should -Be 'Rolle'
        $result.RemainingMinutes | Should -BeIn @(39, 40)
    }

    It 'stops when the role ends within 15 minutes although the token is valid for hours' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddHours(2))
        $session.RoleEndUtc = [datetime]::UtcNow.AddMinutes(10)

        { Assert-SessionLifetime -Session $session } | Should -Throw -ExpectedMessage '*durch: Rolle*Rolle aktiv bis*'
    }

    It 'does not limit an unbounded role' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddMinutes(90))
        $session.RoleEndUtc = $null

        (Assert-SessionLifetime -Session $session).LimitedBy | Should -Be 'Token'
    }

    It 'counts a role through the token (delegation) from the token alone and says so when it stops' {
        $session = New-ConnectedSession -Kind Member -Expires ([datetime]::UtcNow.AddMinutes(10))
        $session.RoleName = $script:TgaName
        $session.RoleDelegated = $true

        $failure = $null

        try {
            Assert-SessionLifetime -Session $session
        }
        catch {
            $failure = $_.Exception.Message
        }

        $failure | Should -Match "Member 'member\.example\.com'.*nur [89] Minuten.*mindestens 15.*durch: Token"
        $failure | Should -Match 'Rolle über Delegation im Token \(ohne eigenes Ende\)'
        $failure | Should -Not -Match 'Rolle aktiv bis'
    }

    It 'stops when the token has no expiry claim' {
        $session = New-ConnectedSession -Kind Member -Expires $null

        { Assert-SessionLifetime -Session $session } | Should -Throw -ExpectedMessage '*exp fehlt*'
    }
}

Describe 'Initialize-GovernanceRole' {
    BeforeAll {
        # -DurationMinutes ist die Vorgabe des Operators (-RoleActivationDurationMinutes); ohne Angabe wird sie gar nicht übergeben.
        # -Parameters reicht weitere Parameter von Initialize-GovernanceRole durch (Justification, TicketNumber, TicketSystem).
        # -RenewExpiringRole ist im Kontext der Erneuerung eingeschaltet ($script:AutoRenew); -NoRenew schaltet es für einen Aufruf aus.
        function Invoke-RoleFlow {
            param(
                [Parameter(Mandatory)]
                [object] $Session,

                [switch] $WhatIf,

                [switch] $NoRenew,

                [object] $DurationMinutes = $null,

                [int] $ActivationTimeoutSeconds = 5,

                [hashtable] $Parameters = @{}
            )

            $script:FlowSession = $Session
            $script:FlowWhatIf = [bool] $WhatIf
            $script:FlowRenew = [bool] ($script:AutoRenew -and -not $NoRenew)
            $script:FlowDuration = $DurationMinutes
            $script:FlowTimeout = $ActivationTimeoutSeconds
            $script:FlowParameters = $Parameters

            Use-GovernanceSession -Session $Session -ScriptBlock {
                $flowParameters = @{
                    Session                  = $script:FlowSession
                    ActivationTimeoutSeconds = $script:FlowTimeout
                    WhatIf                   = $script:FlowWhatIf
                    RenewExpiringRole        = $script:FlowRenew
                }

                foreach ($key in $script:FlowParameters.Keys) {
                    $flowParameters[$key] = $script:FlowParameters[$key]
                }

                if ($null -ne $script:FlowDuration) {
                    $flowParameters.DurationMinutes = $script:FlowDuration
                }

                Initialize-GovernanceRole @flowParameters
            }
        }

        # Eine aktive Rolle, die in $EndMinutes Minuten endet und vor $StartedMinutes Minuten begann (-AssignmentType: wie PIM sie
        # nennt; $null lässt das Feld ganz weg, -End $null wäre eine Zuweisung ohne Ende).
        function New-ExpiringRole {
            param(
                [ValidateSet('TGA', 'GA', 'RA')]
                [string] $Role = 'TGA',

                [AllowNull()]
                [object] $EndMinutes = 4,

                [double] $StartedMinutes = 60,

                [AllowNull()]
                [object] $AssignmentType = 'Activated'
            )

            $definition = Get-TestRole -Key $Role
            $instanceParameters = @{
                RoleName       = $definition.Name
                RoleId         = $definition.Id
                Start          = [datetime]::UtcNow.AddMinutes(-$StartedMinutes)
                End            = if ($null -eq $EndMinutes) { $null } else { [datetime]::UtcNow.AddMinutes([double] $EndMinutes) }
                AssignmentType = $AssignmentType
            }

            return New-TestInstance @instanceParameters
        }

        # Die Rolle nach der Erneuerung: gerade aktiviert, für $Minutes Minuten.
        function New-RenewedRole {
            param(
                [ValidateSet('TGA', 'GA')]
                [string] $Role = 'TGA',

                [double] $Minutes = 480
            )

            $definition = Get-TestRole -Key $Role

            return New-TestInstance -RoleName $definition.Name -RoleId $definition.Id -Start ([datetime]::UtcNow) -End ([datetime]::UtcNow.AddMinutes($Minutes))
        }

        function Get-PostedBody {
            return @($script:Calls | Where-Object { $_.Method -eq 'POST' } | ForEach-Object { $_.Body | ConvertFrom-Json })
        }

        function Get-PolicyReads {
            return @($script:Calls | Where-Object { $_.Url -match 'roleManagementPolicyAssignments' })
        }

        # Index des ersten (oder letzten) Aufrufs, dessen URL passt; -1, wenn es keinen gibt.
        function Get-MatchingCallIndex {
            param(
                [string] $UrlPattern,

                [string] $Method = '',

                [switch] $Last
            )

            $found = -1

            for ($index = 0; $index -lt $script:Calls.Count; $index++) {
                $call = $script:Calls[$index]

                if ($call.Url -match $UrlPattern -and (-not $Method -or $call.Method -eq $Method)) {
                    $found = $index

                    if (-not $Last) {
                        break
                    }
                }
            }

            return $found
        }

        # Eine nur berechtigte Rolle: Die Aktivierung gelingt, danach ist die Rolle aktiv. -Extra ergänzt Set-RoleScenario.
        # Mit TenantDefaultMinutes legt der Tenant die aktive Zuweisung selbst an (Ende nach der Dauer), sonst sind es die festen Zuweisungen.
        function Set-EligibleScenario {
            param(
                [ValidateSet('TGA', 'GA')]
                [string] $Role = 'TGA',

                [hashtable] $Extra = @{}
            )

            $tenantDecides = $Extra.ContainsKey('TenantDefaultMinutes') -and [int] $Extra['TenantDefaultMinutes'] -gt 0
            $setup = @{
                Eligible              = @(New-TestRoleInstances -Role @($Role))
                ActiveAfterActivation = if ($tenantDecides) { @() } else { @(New-TestRoleInstances -Role @($Role)) }
                GovernanceStatus      = @(403, 200)
            }

            foreach ($key in $Extra.Keys) {
                $setup[$key] = $Extra[$key]
            }

            Set-RoleScenario @setup
        }

        # Sitzung nach der ersten Anmeldung. Held: Rollen im gehaltenen Token (wids); SecondTokenRoles: Rollen im Token der zweiten Anmeldung.
        # HomeTenantId: der Tenant des Kontos laut Claim idp (ein Master-Konto im Member trägt hier die ID des Masters).
        # ExtraScopes: weitere Scopes im gehaltenen und im zweiten Token (etwa der optionale Scope zum Beenden).
        function New-RoleFlow {
            param(
                [ValidateSet('Master', 'Member')]
                [string] $Kind = 'Member',

                [string[]] $Held = @(),
                [string[]] $SecondTokenRoles = @(),
                [string] $SecondTokenAccount = '',
                [string] $SecondTokenTenantId = '',
                [switch] $NoSecondToken,
                [object] $IssuedAt = [datetime]::UtcNow.AddMinutes(-5),
                [object] $Expires = [datetime]::UtcNow.AddHours(1),
                [string] $HomeTenantId = '',
                [string[]] $ExtraScopes = @()
            )

            $tenantId = if ($Kind -eq 'Master') { $script:MasterId } else { $script:MemberId }
            $account = "admin@$($Kind.ToLowerInvariant()).example.com"
            $scopes = if ($Kind -eq 'Master') {
                @($script:MasterRequiredScopes) + @($ExtraScopes)
            }
            else {
                @($script:MemberRequiredScopes) + @($ExtraScopes)
            }
            $tokenAccount = if ($SecondTokenAccount) { $SecondTokenAccount } else { $account }
            $tokenTenantId = if ($SecondTokenTenantId) { $SecondTokenTenantId } else { $tenantId }
            $secondToken = ''

            if (-not $NoSecondToken) {
                $secondWids = @($SecondTokenRoles | ForEach-Object { (Get-TestRole -Key $_).Id })
                $secondToken = New-SignInToken -TenantId $tokenTenantId -Account $tokenAccount -Scopes $scopes -Wids $secondWids
            }

            $engine = New-FakeEngine -Token $secondToken -EntryTenantId $tokenTenantId
            $heldWids = @($Held | ForEach-Object { (Get-TestRole -Key $_).Id })
            $sessionParameters = @{
                Kind         = $Kind
                Wids         = $heldWids
                Engine       = $engine
                IssuedAt     = $IssuedAt
                Expires      = $Expires
                HomeTenantId = $HomeTenantId
            }
            $session = New-ConnectedSession @sessionParameters
            $session.RequiredScopes = [string[]] $scopes
            $session.Claims.Scopes = [string[]] $scopes

            if (@($ExtraScopes).Count -gt 0) {
                $session.Claims.Scopes = [string[]] (@($session.Claims.Scopes | Select-Object -Unique))
            }

            return [pscustomobject]@{ Session = $session; Engine = $engine; TenantId = $tenantId }
        }

        function Get-CallIndex {
            param([string] $Method)

            for ($index = 0; $index -lt $script:Calls.Count; $index++) {
                if ($script:Calls[$index].Method -eq $Method) {
                    return $index
                }
            }

            return -1
        }

        function Get-GovernanceCall {
            param([int] $Count = -1)

            $calls = if ($Count -ge 0) { @($script:Calls | Select-Object -First $Count) } else { @($script:Calls) }

            return @($calls | Where-Object { $_.Url -match '/tenantGovernance/' })
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:AutoRenew = $false
        $script:GovernanceRoleIds = @{}
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        Mock Write-Log {}
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        Mock Invoke-AzureApiRequest { Get-ScenarioResponse -Method $Method -Url $Url -TenantId $TenantId -Body $Body }
        Set-RoleScenario
    }

    Context 'the role cases, identical for Master and Member' {
        BeforeDiscovery {
            $roleCases = @(
                @{ Name = 'Tenant Governance Administrator active'; Active = @('TGA'); Eligible = @(); Held = @('TGA'); After = @(); Gov = @(200); Role = 'TGA'; Activates = $false; SecondSignIn = $false; EligibleRead = $false; GovReads = 1; Warn = $false }
                @{ Name = 'Tenant Governance Administrator eligible'; Active = @(); Eligible = @('TGA'); Held = @(); After = @('TGA'); Gov = @(403, 200); Role = 'TGA'; Activates = $true; SecondSignIn = $true; EligibleRead = $true; GovReads = 2; Warn = $false }
                @{ Name = 'Global Administrator active only'; Active = @('GA'); Eligible = @(); Held = @('GA'); After = @(); Gov = @(200); Role = 'GA'; Activates = $false; SecondSignIn = $false; EligibleRead = $true; GovReads = 1; Warn = $true }
                @{ Name = 'Tenant Governance Administrator eligible while Global Administrator is active'; Active = @('GA'); Eligible = @('TGA'); Held = @('GA'); After = @('TGA'); Gov = @(200, 200); Role = 'TGA'; Activates = $true; SecondSignIn = $true; EligibleRead = $true; GovReads = 2; Warn = $false }
                @{ Name = 'both active'; Active = @('TGA', 'GA'); Eligible = @(); Held = @('TGA'); After = @(); Gov = @(200); Role = 'TGA'; Activates = $false; SecondSignIn = $false; EligibleRead = $false; GovReads = 1; Warn = $false }
                @{ Name = 'both eligible'; Active = @(); Eligible = @('TGA', 'GA'); Held = @(); After = @('TGA'); Gov = @(403, 200); Role = 'TGA'; Activates = $true; SecondSignIn = $true; EligibleRead = $true; GovReads = 2; Warn = $false }
                @{ Name = 'Global Administrator eligible only'; Active = @(); Eligible = @('GA'); Held = @(); After = @('GA'); Gov = @(403, 200); Role = 'GA'; Activates = $true; SecondSignIn = $true; EligibleRead = $true; GovReads = 2; Warn = $true }
            )
            $successCases = foreach ($kind in @('Master', 'Member')) {
                foreach ($case in $roleCases) {
                    $case + @{ Kind = $kind }
                }
            }
            $collectionCases = @(
                @{ Name = 'zero active and zero eligible'; ActiveCount = 0; EligibleCount = 0; Ready = $false }
                @{ Name = 'zero active and one eligible'; ActiveCount = 0; EligibleCount = 1; Ready = $true }
                @{ Name = 'zero active and several eligible'; ActiveCount = 0; EligibleCount = 2; Ready = $true }
                @{ Name = 'one active and zero eligible'; ActiveCount = 1; EligibleCount = 0; Ready = $true }
                @{ Name = 'several active and zero eligible'; ActiveCount = 2; EligibleCount = 0; Ready = $true }
            )
            $collectionFlows = foreach ($kind in @('Master', 'Member')) {
                foreach ($case in $collectionCases) {
                    $case + @{ Kind = $kind }
                }
            }
            $null = $successCases
            $null = $collectionFlows
        }

        It '<Kind>: <Name>' -ForEach $successCases {
            $expectedRole = Get-TestRole -Key $Role
            $flow = New-RoleFlow -Kind $Kind -Held $Held -SecondTokenRoles @($Role)
            $setup = @{
                Active                = @(New-TestRoleInstances -Role $Active)
                Eligible              = @(New-TestRoleInstances -Role $Eligible)
                ActiveAfterActivation = @(New-TestRoleInstances -Role $After)
                GovernanceStatus      = $Gov
            }
            Set-RoleScenario @setup

            Invoke-RoleFlow -Session $flow.Session

            $session = $flow.Session
            $expectedSignIns = if ($SecondSignIn) { 2 } else { 1 }
            $expectedStored = if ($SecondSignIn) { 1 } else { 0 }
            $expectedPosts = if ($Activates) { 1 } else { 0 }
            $expectedEligibleReads = if ($EligibleRead) { 1 } else { 0 }
            $expectedWarnings = if ($Warn) { 1 } else { 0 }

            $session.RoleName | Should -Be $expectedRole.Name
            $session.RoleDefinitionId | Should -Be $expectedRole.Id
            $session.RoleActivated | Should -Be $Activates
            $session.RoleReady | Should -BeTrue
            $session.Claims.Wids | Should -Contain $expectedRole.Id
            $session.SignInCount | Should -Be $expectedSignIns
            $session.ForbiddenRetryRemaining | Should -Be 0
            $flow.Engine.Stored.Count | Should -Be $expectedStored

            $posts = @($script:Calls | Where-Object { $_.Method -eq 'POST' })
            $posts.Count | Should -Be $expectedPosts

            if ($Activates) {
                $posted = $posts[0].Body | ConvertFrom-Json
                $posted.roleDefinitionId | Should -Be $expectedRole.Id
                $posted.principalId | Should -Be $script:PrincipalId
                $posted.action | Should -Be 'selfActivate'
            }

            @($script:Calls | Where-Object { $_.Url -match 'roleEligibilityScheduleInstances' }).Count | Should -Be $expectedEligibleReads
            @($script:Calls | Where-Object { $_.TenantId -ne $flow.TenantId }).Count | Should -Be 0

            $reads = @(Get-GovernanceCall)
            $reads.Count | Should -Be $GovReads
            @($reads | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0

            if ($Kind -eq 'Master') {
                $reads[0].Url | Should -Be $script:SettingsEndpoint
            }
            else {
                $reads[0].Url | Should -Match 'governanceInvitations\?\$filter='
            }

            if ($Activates) {
                # Genau ein Governance-Lesezugriff liegt vor der Aktivierung.
                $postIndex = Get-CallIndex -Method 'POST'
                @(Get-GovernanceCall -Count $postIndex).Count | Should -Be 1
            }

            Should -Invoke Write-Log -Times $expectedWarnings -Exactly -ParameterFilter { $Level -eq 'WARN' }
        }

        It 'stores Provisioned metadata and never repeats PIM activation while token wids propagates' {
            Set-EligibleScenario -Role TGA
            $flow = New-RoleFlow -Kind Member
            $firstToken = New-SignInToken -TenantId $flow.TenantId -Account 'admin@member.example.com' -Scopes $flow.Session.RequiredScopes -Wids @($script:GaId)
            $secondToken = New-SignInToken -TenantId $flow.TenantId -Account 'admin@member.example.com' -Scopes $flow.Session.RequiredScopes -Wids @($script:TgaId)
            $tokenQueue = [System.Collections.Generic.Queue[string]]::new()
            $tokenQueue.Enqueue($firstToken)
            $tokenQueue.Enqueue($secondToken)
            $acquireInteractive = {
                param($TenantId, $Scopes, $ClientId, $RedirectUri, $LoginHint, $CancellationToken)

                $entry = [pscustomobject]@{
                    Token     = $tokenQueue.Dequeue()
                    TenantId  = $TenantId
                    ExpiresAt = [datetimeoffset]::UtcNow.AddHours(1)
                }

                return [System.Threading.Tasks.Task]::FromResult([object] $entry)
            }.GetNewClosure()
            $flow.Engine.Msal | Add-Member -MemberType ScriptMethod -Name AcquireInteractiveAsync -Force -Value $acquireInteractive
            Mock Test-InteractiveHost { $true }
            Mock Read-GovernanceRolePropagationDecision { 'Retry' }

            Invoke-RoleFlow -Session $flow.Session

            $activationPosts = @(
                $script:Calls | Where-Object {
                    $_.Method -eq 'POST' -and
                    $_.Url -match 'roleAssignmentScheduleRequests' -and
                    ([string] ($_.Body | ConvertFrom-Json).action) -eq 'selfActivate'
                }
            )
            $activationPosts.Count | Should -Be 1
            $flow.Session.SignInCount | Should -Be 3
            $flow.Session.Claims.Wids | Should -Contain $script:TgaId
            $flow.Session.RoleActivationStatus | Should -BeExactly 'Provisioned'
            $flow.Session.RoleActivationId | Should -Not -BeNullOrEmpty
            $flow.Session.RoleActivationRoleDefinitionId | Should -BeExactly $script:TgaId
            $flow.Session.RoleActivationStartUtc | Should -Not -BeNullOrEmpty
            $flow.Session.RoleActivationEndUtc | Should -Not -BeNullOrEmpty
            Should -Invoke Read-GovernanceRolePropagationDecision -Times 1 -Exactly
        }

        # Die Graph-Engine darf bei PIM value einen einzelnen PSCustomObject statt object[] liefern. Vor dem
        # Count-Entscheid im Primärrollenfilter muss deshalb null, ein Objekt und mehrere Objekte identisch normalisiert sein.
        It '<Kind>: normalizes zero, one and several PIM assignments before the primary-role Count check for <Name>' -ForEach $collectionFlows {
            $active = @(
                for ($index = 0; $index -lt $ActiveCount; $index++) {
                    New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(1 + $index))
                }
            )
            $eligible = @(
                for ($index = 0; $index -lt $EligibleCount; $index++) {
                    New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(2 + $index))
                }
            )
            $flowParameters = @{ Kind = $Kind }

            if ($ActiveCount -gt 0) {
                $flowParameters.Held = @('TGA')
            }

            if ($EligibleCount -gt 0) {
                $flowParameters.SecondTokenRoles = @('TGA')
            }

            $flow = New-RoleFlow @flowParameters
            $governanceStatus = if ($EligibleCount -gt 0) { @(403, 200) } else { @(200) }
            $scenario = @{
                Active                = $active
                Eligible              = $eligible
                ActiveAfterActivation = @(New-TestRoleInstances -Role @('TGA'))
                GovernanceStatus      = $governanceStatus
                ScalarPimValue        = $true
            }
            Set-RoleScenario @scenario

            if ($Ready) {
                { Invoke-RoleFlow -Session $flow.Session } | Should -Not -Throw
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.RoleName | Should -Be $script:TgaName
            }
            else {
                { Invoke-RoleFlow -Session $flow.Session } |
                    Should -Throw -ExpectedMessage '*weder eine aktive noch eine in PIM aktivierbare Zuweisung*'
                $flow.Session.RoleReady | Should -BeFalse
            }

            $eligibleReads = if ($ActiveCount -gt 0) { 0 } else { 1 }
            @($script:Calls | Where-Object { $_.Url -match 'roleEligibilityScheduleInstances' }).Count |
                Should -Be $eligibleReads
        }

        It 'checks the primary PIM role count only through explicit array semantics' {
            $tokens = $null
            $errors = $null
            $pimPath = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit\Pim.ps1'
            $pimAst = [System.Management.Automation.Language.Parser]::ParseFile($pimPath, [ref] $tokens, [ref] $errors)
            @($errors).Count | Should -Be 0
            $function = $pimAst.Find({
                    param($node)
                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -eq 'Initialize-GovernanceRole'
                }, $true)

            $function.Body.Extent.Text | Should -Match '\$primaryActiveMatches\s*=\s*@\('
            $function.Body.Extent.Text | Should -Match 'if\s*\(@\(\$primaryActive\)\.Count\s*-eq\s*0\)'
            $function.Body.Extent.Text | Should -Not -Match 'if\s*\(\$primaryActive\.Count\s*-eq\s*0\)'
        }

        It 'keeps null, empty, scalar, deserialized and multiple PIM response shapes stable: <_>' -ForEach @(
            'null'
            'empty array'
            'one PSCustomObject'
            'one deserialized Graph object'
            'multiple objects'
        ) {
            $shape = $_
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            $tgaEntry = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(1))
            $gaEntry = New-TestInstance -RoleName $script:GaName -RoleId $script:GaId -End ([datetime]::UtcNow.AddHours(2))
            $pimShapeValue = switch ($shape) {
                'null' { $null }
                'empty array' { @() }
                'one PSCustomObject' { $tgaEntry }
                'one deserialized Graph object' { $tgaEntry | ConvertTo-Json -Depth 20 -Compress | ConvertFrom-Json }
                'multiple objects' { @($tgaEntry, $gaEntry) }
            }
            Set-RoleScenario -Active $pimShapeValue -GovernanceStatus @(200) -ScalarPimValue

            if ($shape -in @('null', 'empty array')) {
                { Invoke-RoleFlow -Session $flow.Session } |
                    Should -Throw -ExpectedMessage '*weder eine aktive noch eine in PIM aktivierbare Zuweisung*'
                $flow.Session.RoleReady | Should -BeFalse
            }
            else {
                { Invoke-RoleFlow -Session $flow.Session } | Should -Not -Throw
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.RoleName | Should -Be $script:TgaName
            }
        }

        It 'normalizes an extended System.Object role entry whose own Count property is absent' {
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            $singleRole = [object]::new()
            $singleRole | Add-Member -MemberType NoteProperty -Name RoleName -Value $script:TgaName
            $singleRole | Add-Member -MemberType NoteProperty -Name RoleDefinitionId -Value $script:TgaId
            $singleRole | Add-Member -MemberType NoteProperty -Name DirectoryScopeId -Value '/'
            $singleRole | Add-Member -MemberType NoteProperty -Name AssignmentType -Value 'Activated'
            $singleRole | Add-Member -MemberType NoteProperty -Name StartUtc -Value ([datetime]::UtcNow.AddHours(-1))
            $singleRole | Add-Member -MemberType NoteProperty -Name EndUtc -Value ([datetime]::UtcNow.AddHours(1))
            $script:SinglePimRole = $singleRole
            Mock Get-GovernanceRoleInstance {
                param($Kind)

                if ($Kind -eq 'Active') {
                    return $script:SinglePimRole
                }

                return @()
            }
            Set-RoleScenario -GovernanceStatus @(200)

            { $singleRole.Count } | Should -Throw -ExpectedMessage '*Count*'
            { Invoke-RoleFlow -Session $flow.Session } | Should -Not -Throw
            $flow.Session.RoleReady | Should -BeTrue
            $flow.Session.RoleName | Should -Be $script:TgaName
        }

        It 'rethrows the original Count failure ErrorRecord without replacing its PropertyNotFound location' {
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            Set-RoleScenario -GovernanceStatus @(200)
            Mock Get-GovernanceRoleInstance {
                param($Kind)

                if ($Kind -eq 'Active') {
                    $singleRole = [object]::new()
                    $singleRole | Add-Member -MemberType NoteProperty -Name RoleName -Value $script:TgaName

                    try {
                        $null = $singleRole.Count
                    }
                    catch {
                        $script:OriginalPimCountException = $_.Exception
                        throw
                    }
                }

                return @()
            }
            $caught = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $caught = $_
            }

            $caught | Should -Not -BeNullOrEmpty
            $caught.Exception.Message | Should -Match '(?i)Count'
            $caught.FullyQualifiedErrorId | Should -Match 'PropertyNotFound'
            $caught.FullyQualifiedErrorId | Should -Not -Match '^RuntimeException$'
            $caught.ScriptStackTrace | Should -Match 'Pim\.ps1|Invoke-GovernanceHandshake\.Tests\.ps1'
            [object]::ReferenceEquals($caught.Exception, $script:OriginalPimCountException) | Should -BeTrue
        }

        It 'does not resolve a duration for an active required PIM role or an active permanent required role' -ForEach @(
            @{ AssignmentType = 'Activated'; End = ([datetime]::UtcNow.AddHours(1)) }
            @{ AssignmentType = 'Assigned'; End = $null }
        ) {
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            $active = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End $End -AssignmentType $AssignmentType
            Set-RoleScenario -Active @($active) -GovernanceStatus @(200)
            $global:DurationProviderCalls = 0
            $provider = {
                $global:DurationProviderCalls++
                return 120
            }

            { Invoke-RoleFlow -Session $flow.Session -Parameters @{ DurationProvider = $provider } } |
                Should -Not -Throw

            $global:DurationProviderCalls | Should -Be 0
            Remove-Variable -Name DurationProviderCalls -Scope Global -ErrorAction SilentlyContinue
        }

        It 'invokes the shared Console duration reader only when the required role is eligible but inactive' {
            $flow = New-RoleFlow -Kind Master -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)
            $global:DurationProviderCalls = 0
            $provider = {
                $global:DurationProviderCalls++
                return [int] (Read-GovernanceToolkitPimDurationHours -RequestedHours 4 -WasSupplied) * 60
            }

            Invoke-RoleFlow -Session $flow.Session -Parameters @{ DurationProvider = $provider }

            $global:DurationProviderCalls | Should -Be 1
            $flow.Session.RoleActivated | Should -BeTrue
            Remove-Variable -Name DurationProviderCalls -Scope Global -ErrorAction SilentlyContinue
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Message -eq "Die Rolle '$($script:TgaName)' ist über PIM verfügbar, aber noch nicht aktiv."
            }
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'POST' -and
                $Body -like '*PT4H*'
            }
        }

        It 'uses the refreshed TGA token for RequestAcceptance without a relationship or invitation preflight' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA') -ExtraScopes @('TenantGovernance-Request.ReadWrite.All')
            Set-EligibleScenario -Role TGA -Extra @{ GovernanceStatus = @(403, 200) }

            Invoke-RoleFlow -Session $flow.Session -Parameters @{
                DurationProvider  = { 120 }
                AccessCapability  = 'RequestAcceptance'
            }

            $flow.Session.RoleName | Should -BeExactly $script:TgaName
            $flow.Session.RoleDefinitionId | Should -BeExactly $script:TgaId
            $flow.Session.Claims.Wids | Should -Contain $script:TgaId
            $flow.Session.Claims.Wids | Should -Not -Contain $script:RaId
            $flow.Session.Claims.Scopes | Should -Contain 'TenantGovernance-Request.ReadWrite.All'
            @(Get-GovernanceCall | Where-Object {
                    $_.Url -match 'governanceInvitations|governanceRelationships|governanceRequests'
                }).Count | Should -Be 0
        }

        It 'does not resolve a duration for an active permanent fallback Global Administrator' {
            $flow = New-RoleFlow -Kind Master -Held @('GA')
            $activeGa = New-TestInstance -RoleName $script:GaName -RoleId $script:GaId -End $null -AssignmentType 'Assigned'
            Set-RoleScenario -Active @($activeGa) -GovernanceStatus @(200)
            $global:DurationProviderCalls = 0
            $provider = {
                $global:DurationProviderCalls++
                return 120
            }

            Invoke-RoleFlow -Session $flow.Session -Parameters @{ DurationProvider = $provider }

            $flow.Session.RoleName | Should -Be $script:GaName
            $global:DurationProviderCalls | Should -Be 0
            Remove-Variable -Name DurationProviderCalls -Scope Global -ErrorAction SilentlyContinue
        }

        It 'resolves the duration for an eligible but inactive fallback Global Administrator' {
            $flow = New-RoleFlow -Kind Master -SecondTokenRoles @('GA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('GA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('GA')) -GovernanceStatus @(403, 200)
            $global:DurationProviderCalls = 0
            $provider = {
                $global:DurationProviderCalls++
                return 120
            }

            Invoke-RoleFlow -Session $flow.Session -Parameters @{ DurationProvider = $provider }

            $flow.Session.RoleName | Should -Be $script:GaName
            $flow.Session.RoleActivated | Should -BeTrue
            $global:DurationProviderCalls | Should -Be 1
            Remove-Variable -Name DurationProviderCalls -Scope Global -ErrorAction SilentlyContinue
        }

        It 'uses the toolkit context resolver when a later Member activation needs a duration' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)
            $global:DurationProviderCalls = 0
            $provider = {
                $global:DurationProviderCalls++
                return 180
            }
            $global:GovernanceToolkitSessionContext = [pscustomobject]@{
                GoverningTenantFqdn            = 'master.example.com'
                MasterSession                  = [pscustomobject]@{}
                RoleActivationDurationProvider = $provider
            }

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            finally {
                Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue
            }

            $flow.Session.RoleActivated | Should -BeTrue
            $global:DurationProviderCalls | Should -Be 1
            Remove-Variable -Name DurationProviderCalls -Scope Global -ErrorAction SilentlyContinue
            Should -Invoke Invoke-AzureApiRequest -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'POST' -and $Body -like '*PT3H*'
            }
        }

        It 'fails without requesting a duration when neither supported role is active or eligible' {
            $flow = New-RoleFlow -Kind Master
            Set-RoleScenario -Active @() -Eligible @() -GovernanceStatus @(403)
            $global:DurationProviderCalls = 0
            $provider = {
                $global:DurationProviderCalls++
                return 120
            }

            {
                Invoke-RoleFlow -Session $flow.Session -Parameters @{ DurationProvider = $provider }
            } | Should -Throw -ExpectedMessage '*weder eine aktive noch eine in PIM aktivierbare Zuweisung*'

            $global:DurationProviderCalls | Should -Be 0
            Remove-Variable -Name DurationProviderCalls -Scope Global -ErrorAction SilentlyContinue
        }

        It 'suppresses the inner PIM short error while an outer toolkit diagnostic prompt is active' {
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            Set-RoleScenario -GovernanceStatus @(200)
            Mock Get-GovernanceRoleInstance {
                param($Kind)

                if ($Kind -eq 'Active') {
                    $singleRole = [object]::new()
                    $null = $singleRole.Count
                }

                return @()
            }
            $global:GovernanceToolkitSessionContext = [pscustomobject]@{
                MasterSession = $flow.Session
            }
            $caught = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $caught = $_
            }
            finally {
                Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue
            }

            $caught | Should -Not -BeNullOrEmpty
            (Get-GovernanceConciseErrorMessage -ErrorRecord $caught) |
                Should -Match "PIM-Rollen in 'master.example.com'.*fehlgeschlagen.*Count"
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Level -eq 'ERROR' }
        }

        It '<_>: stops naming account, tenant and both role names when the account holds neither role' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -Match ([regex]::Escape($flow.Session.Account))
            $failure | Should -Match ([regex]::Escape($flow.Session.TenantFqdn))
            $failure | Should -Match ([regex]::Escape($flow.Session.TenantId))
            $failure | Should -Match 'Tenant Governance Administrator'
            $failure | Should -Match 'Global Administrator'
            @(Get-GovernanceCall).Count | Should -Be 0
            @($script:Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeFalse
        }

        It '<_>: stops without a second sign-in when the Global Administrator activation waits for approval' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('GA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('GA')) -GovernanceStatus @(403) -ActivationStatus 'PendingApproval'

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*'Global Administrator'*Genehmigung*PendingApproval*"

            $flow.Engine.Msal.Calls.Count | Should -Be 0
            $flow.Session.SignInCount | Should -Be 1
            $flow.Session.RoleReady | Should -BeFalse
            @(Get-GovernanceCall).Count | Should -Be 1
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq 'WARN' -and $Message -like "*Rückfall auf 'Global Administrator'*" }
        }
    }

    Context 'token freshness (decided by the wids claim only)' {
        It 'replaces a held token without the active role by a second sign-in (stale token)' {
            $flow = New-RoleFlow -Kind Member -Held @() -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.SignInCount | Should -Be 2
            $flow.Session.Claims.Wids | Should -Contain $script:TgaId
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Engine.Stored.Count | Should -Be 1
            $flow.Engine.Msal.Calls[0].RedirectUri | Should -BeExactly 'http://localhost'
            @($script:Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 2
        }

        It 'keeps a token that was issued before the role started but already has the role in wids' {
            $roleStart = [datetime]::UtcNow.AddHours(-1)
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -IssuedAt ([datetime]::UtcNow.AddHours(-3)) -SecondTokenRoles @('TGA')
            $active = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Start $roleStart -End ([datetime]::UtcNow.AddHours(1))
            Set-RoleScenario -Active @($active) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.SignInCount | Should -Be 1
            $flow.Engine.Msal.Calls.Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 1
        }

        It 'does not take a token for fresh only because it was issued after the role started' {
            $roleStart = [datetime]::UtcNow.AddHours(-2)
            $flow = New-RoleFlow -Kind Member -Held @() -IssuedAt ([datetime]::UtcNow.AddMinutes(-3)) -SecondTokenRoles @('TGA')
            $active = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -Start $roleStart -End ([datetime]::UtcNow.AddHours(1))
            Set-RoleScenario -Active @($active) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.SignInCount | Should -Be 2
            $flow.Engine.Stored.Count | Should -Be 1
        }

        It 'stops the tenant when the second sign-in is with another account and stores nothing' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA') -SecondTokenAccount 'other@member.example.com'
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*als 'other@member.example.com'*dasselbe Konto 'admin@member.example.com'*"

            $flow.Engine.Stored.Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.Claims.Wids | Should -Not -Contain $script:TgaId
            @(Get-GovernanceCall).Count | Should -Be 1
        }

        It 'stops the tenant when the role is still missing after the second sign-in' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @()
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' fehlt auch nach der zweiten Anmeldung*"

            $flow.Session.SignInCount | Should -Be 2
            $flow.Engine.Stored.Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'stops the tenant when the second sign-in does not complete' {
            $flow = New-RoleFlow -Kind Member -NoSecondToken
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*zweite Anmeldung*nicht abgeschlossen*'

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'WARN' -and $Message -eq 'Sign-in did not complete for member.example.com'
            }
            $flow.Session.RoleReady | Should -BeFalse
        }
    }

    Context 'activation and the 403 behavior of the governance API' {
        It 'allows exactly one retry of a 403 after the activation and resets the counter' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 403, 200)

            Invoke-RoleFlow -Session $flow.Session

            $script:Sleeps | Should -Be @(4)
            @(Get-GovernanceCall).Count | Should -Be 3
            $flow.Session.ForbiddenRetryRemaining | Should -Be 0
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'does not retry the 403 before the activation' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            $postIndex = Get-CallIndex -Method 'POST'
            @(Get-GovernanceCall -Count $postIndex).Count | Should -Be 1
            $script:Sleeps.Count | Should -Be 0
        }

        It 'stops the tenant when the governance read still fails after the second sign-in and the single retry' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 403, 403)

            $caught = $null

            try { Invoke-RoleFlow -Session $flow.Session } catch { $caught = $_ }

            $caught.Exception.Data['GovernanceFriendlyMessage'] |
                Should -BeLike "*schlägt auch mit der Rolle 'Tenant Governance Administrator' im Token fehl*"
            $caught.Exception.Data['GraphStatusCode'] | Should -Be 403

            @(Get-GovernanceCall).Count | Should -Be 3
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'counts an assignment that exists already as not activated by the script' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            $setup = @{
                Eligible                = @(New-TestRoleInstances -Role @('TGA'))
                ActiveAfterActivation   = @(New-TestRoleInstances -Role @('TGA'))
                GovernanceStatus        = @(403, 200)
                ActivationAlreadyExists = $true
            }
            Set-RoleScenario @setup

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 2
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'plans only: under -WhatIf an eligible role is not activated and no token is replaced' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403)

            Invoke-RoleFlow -Session $flow.Session -WhatIf

            $flow.Session.RoleSkippedByWhatIf | Should -BeTrue
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.RoleName | Should -Be $script:TgaName
            $flow.Session.SignInCount | Should -Be 1
            @($script:Calls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 1
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like "WhatIf: Die Rolle 'Tenant Governance Administrator'*würde*aktiviert*" }
        }

        It 'works as usual under -WhatIf when the role is active and in the token' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session -WhatIf

            $flow.Session.RoleReady | Should -BeTrue
            $flow.Session.RoleSkippedByWhatIf | Should -BeFalse
        }

        It 'warns once when the Global Administrator is used, also when it is already active, and names the remaining time' {
            $flow = New-RoleFlow -Kind Master -Held @('GA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('GA')) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:GaName
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'WARN' -and $Message -like "*Rückfall auf 'Global Administrator'*ist bereits aktiv, Restlaufzeit * Minuten;*"
            }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -ne 'WARN' -and $Message -like "*'Global Administrator'*bereits aktiv, Restlaufzeit * Minuten (gültig bis *)." }
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like '*wird verwendet*' }
        }

        It 'warns once when the Global Administrator has to be activated' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('GA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('GA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('GA')) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'WARN' -and $Message -like "*Rückfall auf 'Global Administrator'*ist berechtigt und wird aktiviert*"
            }
        }

        It 'does not warn when the Tenant Governance Administrator is used' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA', 'GA')) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Level -eq 'WARN' }
        }

        It 'remembers the activation on the session when a later step fails' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA') -SecondTokenAccount 'other@member.example.com'
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*dasselbe Konto*'

            $flow.Session.RoleActivated | Should -BeTrue
            $flow.Session.RoleReady | Should -BeFalse
        }
    }

    Context 'remaining lifetime' {
        It 'stops when the token lifetime is too short' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -Expires ([datetime]::UtcNow.AddMinutes(10))
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*Restlaufzeit*Member 'member.example.com'*mindestens 15*durch: Token*"

            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'is limited by a role end that comes before the token end' {
            $roleEnd = [datetime]::UtcNow.AddMinutes(40)
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -Expires ([datetime]::UtcNow.AddHours(2))
            Set-RoleScenario -Active @(New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End $roleEnd) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleReady | Should -BeTrue
            $flow.Session.RoleEndUtc | Should -Not -BeNullOrEmpty
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeLessThan ([datetime]::UtcNow.AddMinutes(41))
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                -not $Detail -and $Message -match '^Rollenaktivierung: \d{2}:\d{2}–\d{2}:\d{2} Uhr$'
            }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                -not $Detail -and $Message -match '^Aktuelles Token gültig für weitere (119|120) Minuten\.$'
            }
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter {
                -not $Detail -and $Message -like '*Restlaufzeit*begrenzt durch: Rolle*'
            }
        }

        It 'shows role activation and token lifetime separately after role resolution and keeps long lines for the log file' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -Expires ([datetime]::UtcNow.AddMinutes(77))
            Set-RoleScenario -Active @(New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddHours(5))) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Symbol -eq 'Done' -and -not $Detail -and $Message -eq "Rolle 'Tenant Governance Administrator' ist bereits aktiv."
            }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                -not $Detail -and $Indent -eq 1 -and $Message -match '^Rollenaktivierung: \d{2}:\d{2}–\d{2}:\d{2} Uhr$'
            }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                -not $Detail -and $Indent -eq 1 -and $Message -match '^Aktuelles Token gültig für weitere (76|77) Minuten\.$'
            }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Detail -and $Message -match "^Rolle 'Tenant Governance Administrator' in member\.example\.com: bereits aktiv; Restlaufzeit (76|77) Minuten \(begrenzt durch: Token\); Anmeldungen: \d+\.$"
            }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Detail -and $Message -like "Rolle 'Tenant Governance Administrator' ist in member.example.com bereits aktiv, Restlaufzeit *" }
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { -not $Detail -and $Message -like '*bereits aktiv, Restlaufzeit*' }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Detail -and $Message -like "Governance-Lesezugriff in 'member.example.com': HTTP 200." }
        }

        It 'stops when the role that was just activated ends within 15 minutes although the token is valid for hours (the eligibility ends sooner)' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA') -Expires ([datetime]::UtcNow.AddHours(2))
            $shortActivation = New-RenewedRole -Minutes 10
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @($shortActivation) -GovernanceStatus @(403, 200)

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*durch: Rolle*'

            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'counts the latest end among two active assignments of the same role' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -Expires ([datetime]::UtcNow.AddHours(3))
            $early = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(10))
            $late = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(90))
            Set-RoleScenario -Active @($early, $late) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleReady | Should -BeTrue
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(80))
            @(Get-PostedBody).Count | Should -Be 0
        }

        It 'would renew on the early assignment alone with -RenewExpiringRole (control for the case above)' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA') -Expires ([datetime]::UtcNow.AddHours(3))
            $early = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(10))
            Set-RoleScenario -Active @($early) -ActiveAfterActivation @(New-RenewedRole) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session -Parameters @{ RenewExpiringRole = $true }

            @(Get-PostedBody).action | Should -Be @('selfDeactivate', 'selfActivate')
        }

        It 'does not limit the work when one of two assignments has no end' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -Expires ([datetime]::UtcNow.AddMinutes(100))
            $early = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(20))
            $permanent = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End $null
            Set-RoleScenario -Active @($early, $permanent) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleEndUtc | Should -BeNullOrEmpty
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'uses the end of the activated assignments after an activation' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            $activated = New-TestInstance -RoleName $script:TgaName -RoleId $script:TgaId -End ([datetime]::UtcNow.AddMinutes(55))
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA')) -ActiveAfterActivation @($activated) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeLessThan ([datetime]::UtcNow.AddMinutes(56))
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(50))
        }
    }

    Context 'activation duration: none of its own unless the operator gave one (the PIM policy is never read)' {
        BeforeEach {
            $script:Logged = [System.Collections.Generic.List[object]]::new()
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        }

        It '<_>: sends no duration of its own when the operator gave none, and takes the remaining time from the end of the resulting assignment' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = 120 }

            Invoke-RoleFlow -Session $flow.Session

            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 1
            $posted[0].action | Should -Be 'selfActivate'
            @($posted[0].PSObject.Properties.Name) | Should -Be @('action', 'principalId', 'roleDefinitionId', 'directoryScopeId', 'justification')
            @($script:Calls | Where-Object { $_.Url -match 'policies|roleManagementPolic' }).Count | Should -Be 0

            $flow.Session.RoleActivated | Should -BeTrue
            $flow.Session.RoleReady | Should -BeTrue
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(115))
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeLessThan ([datetime]::UtcNow.AddMinutes(121))

            @($script:Logged | Where-Object { $_.Message -eq 'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Die Rolle 'Tenant Governance Administrator' ist in * noch nicht aktiv. Aktiviere sie über PIM ohne eigene Dauer (der Tenant legt sie fest)..." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "PIM-Rolle 'Tenant Governance Administrator' in * aktiviert (Status: Provisioned, gültig bis *, vom Tenant festgelegte Dauer: 120 Minuten)." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Rolle 'Tenant Governance Administrator' in *: neu aktiviert; Restlaufzeit * Minuten*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -eq "Rolle 'Tenant Governance Administrator' aktiviert." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match '^Rollenaktivierung: \d{2}:\d{2}–\d{2}:\d{2} Uhr$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match '^Aktuelles Token gültig für weitere \d+ Minuten\.$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
        }

        It 'takes whatever the tenant decides: a duration of <Minutes> minutes ends <Minutes> minutes after the start' -ForEach @(
            @{ Minutes = 30 }
            @{ Minutes = 120 }
            @{ Minutes = 480 }
            @{ Minutes = 1440 }
        ) {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = $Minutes }

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleReady | Should -BeTrue
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes($Minutes - 2))
            ([datetime] $flow.Session.RoleEndUtc).ToUniversalTime() | Should -BeLessThan ([datetime]::UtcNow.AddMinutes($Minutes + 1))
            @($script:Logged | Where-Object { $_.Message -like "*vom Tenant festgelegte Dauer: $Minutes Minuten)." }).Count | Should -Be 1
        }

        It 'keeps the 15-minute rule: a tenant that grants only 10 minutes activates the role, and the tenant is stopped' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = 10 }

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage "*Restlaufzeit*Member 'member.example.com'*mindestens 15*durch: Rolle*"

            @(Get-PostedBody).Count | Should -Be 1
            $flow.Session.RoleActivated | Should -BeTrue
            $flow.Session.RoleReady | Should -BeFalse
        }

        It '<_>: sends the operator value and says that it is the operator value' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = 480 }

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 90

            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 1
            $posted[0].scheduleInfo.expiration.type | Should -Be 'AfterDuration'
            $posted[0].scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
            @($script:Logged | Where-Object { $_.Message -eq 'Aktivierungsdauer: 90 Minuten (Vorgabe des Operators)' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Die Rolle 'Tenant Governance Administrator' ist in * noch nicht aktiv. Aktiviere sie über PIM für 90 Minuten..." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like '*vom Tenant festgelegte Dauer*' }).Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeTrue
        }

        It '<_>: sends an operator value above what the tenant allows as it is, and the tenant fails with the refusal of the tenant: nothing is capped or retried' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = 120; MaximumMinutes = 120 }

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session -DurationMinutes 600
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike "*Die PIM-Aktivierung der Rolle 'Tenant Governance Administrator' wurde abgelehnt (ExpirationRule): Die angeforderte Dauer von 600 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig*"
            $failure.Contains("error.code='RoleAssignmentRequestPolicyValidationFailed', error.message='The following policy rules failed: [""ExpirationRule""]'") | Should -BeTrue
            $failure | Should -BeLike '*Bitte -RoleActivationDurationMinutes verringern oder weglassen.'

            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 1
            $posted[0].scheduleInfo.expiration.duration | Should -Be 'PT10H'
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
        }

        It 'accepts an operator value that the tenant allows' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = 120; MaximumMinutes = 120 }

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 120

            @(Get-PostedBody)[0].scheduleInfo.expiration.duration | Should -Be 'PT2H'
            $flow.Session.RoleReady | Should -BeTrue
        }

        It '<_>: stops that tenant with "Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben" when it refuses a request without a duration, and sends nothing else' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ DurationRefusal = 'The following policy rules failed: ["ExpirationRule"]' }

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike 'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. *'
            $failure | Should -BeLike "*Die PIM-Aktivierung der Rolle 'Tenant Governance Administrator' wurde ohne eigene Dauer angefordert (kein scheduleInfo) und mit HTTP 400 abgelehnt*"
            $failure | Should -BeLike '*Das Skript rät keinen Wert und sendet den Request nicht erneut; die Rolle wurde nicht aktiviert.'

            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 1
            @($posted[0].PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like 'Aktivierungsdauer: * Minuten*' }).Count | Should -Be 0
        }

        It 'recognizes the refusal by its text, not only by ExpirationRule: <Name>' -ForEach @(
            @{ Name = 'scheduleInfo'; Text = 'The scheduleInfo property is required.' }
            @{ Name = 'expiration'; Text = 'The expiration type is required.' }
            @{ Name = 'duration'; Text = 'An activation duration is required.' }
            @{ Name = 'Dauer'; Text = 'Die Dauer der Aktivierung ist erforderlich.' }
        ) {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ DurationRefusal = $Text }

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage 'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. *'

            @(Get-PostedBody).Count | Should -Be 1
        }

        It 'lets the operator out of that stop: with -RoleActivationDurationMinutes the same tenant activates' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ DurationRefusal = 'ExpirationRule'; TenantDefaultMinutes = 480 }

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 90

            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 1
            $posted[0].scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'does not call another refusal a missing duration: MfaRule' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ DurationRefusal = 'MfaRule: multi-factor authentication is required' }

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike "*Die PIM-Aktivierung der Rolle 'Tenant Governance Administrator' verlangt MFA*"
            $failure | Should -Not -BeLike 'Das Tenant verlangt*'
        }

        It 'counts only HTTP 400 as a missing duration' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ DurationRefusal = 'ExpirationRule'; DurationRefusalStatus = 500 }
            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -Not -BeNullOrEmpty
            $failure | Should -Not -BeLike 'Das Tenant verlangt*'
        }

        It 'activates the Global Administrator fallback role without a duration of its own and warns once about the fallback' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('GA')
            Set-EligibleScenario -Role GA -Extra @{ TenantDefaultMinutes = 120 }

            Invoke-RoleFlow -Session $flow.Session

            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 1
            $posted[0].roleDefinitionId | Should -Be $script:GaId
            @($posted[0].PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'
            $flow.Session.RoleName | Should -Be $script:GaName
            $flow.Session.RoleReady | Should -BeTrue
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Rückfall auf 'Global Administrator'*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "*Global Administrator*vom Tenant festgelegte Dauer: 120 Minuten)." }).Count | Should -Be 1
        }

        It '<_>: under -WhatIf says that the role would be activated without a duration of its own and activates nothing' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('TGA')
            Set-EligibleScenario

            Invoke-RoleFlow -Session $flow.Session -WhatIf

            @($script:Calls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $flow.Session.RoleSkippedByWhatIf | Should -BeTrue
            $flow.Session.RolePlan | Should -Be 'ist berechtigt, aber nicht aktiv, und würde ohne eigene Dauer (der Tenant legt sie fest) aktiviert'
            @($script:Logged | Where-Object { $_.Message -like "WhatIf: Die Rolle 'Tenant Governance Administrator' in * ist berechtigt, aber nicht aktiv, und würde ohne eigene Dauer (der Tenant legt sie fest) aktiviert." }).Count | Should -Be 1
        }

        It '<_>: under -WhatIf says how long the role would be activated when the operator gave a duration' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -SecondTokenRoles @('TGA')
            Set-EligibleScenario

            Invoke-RoleFlow -Session $flow.Session -WhatIf -DurationMinutes 90

            @($script:Calls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $flow.Session.RolePlan | Should -Be 'ist berechtigt, aber nicht aktiv, und würde für 90 Minuten aktiviert'
            @($script:Logged | Where-Object { $_.Message -eq 'Aktivierungsdauer: 90 Minuten (Vorgabe des Operators)' }).Count | Should -Be 1
        }

        It 'does not activate, deactivate or name a duration when the active role has enough time left' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 60) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 90

            @(Get-PostedBody).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like 'Aktivierungsdauer:*' }).Count | Should -Be 0
        }

        It 'refuses an operator value that is not longer than the 15 minutes every tenant needs before anything is activated: <Minutes>' -ForEach @(
            @{ Minutes = 10 }
            @{ Minutes = 15 }
        ) {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario

            { Invoke-RoleFlow -Session $flow.Session -DurationMinutes $Minutes } |
                Should -Throw -ExpectedMessage "*vorgegebene Aktivierungsdauer von $Minutes Minuten*genügt nicht*länger als 15 Minuten*weder aktiviert noch deaktiviert*erhöhen oder weglassen*"

            @(Get-PostedBody).Count | Should -Be 0
            $flow.Session.RoleActivated | Should -BeFalse
        }

        It 'sends the justification and the ticket values with the activation, with and without a duration' -ForEach @('with', 'without') {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario
            $duration = if ($_ -eq 'with') { 90 } else { $null }

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes $duration -Parameters @{ Justification = 'CID-2606'; TicketNumber = 'CHG-1'; TicketSystem = 'ITSM' }

            $posted = @(Get-PostedBody)[0]
            $posted.justification | Should -Be 'CID-2606'
            $posted.ticketInfo.ticketNumber | Should -Be 'CHG-1'
            $posted.ticketInfo.ticketSystem | Should -Be 'ITSM'
            (@($posted.PSObject.Properties.Name) -contains 'scheduleInfo') | Should -Be ($_ -eq 'with')
        }
    }

    Context 'renewal of an active role with too little time left (only with -RenewExpiringRole; Master and Member alike)' {
        BeforeEach {
            $script:AutoRenew = $true
            $script:Logged = [System.Collections.Generic.List[object]]::new()
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        }

        It '<_>: renews a PIM activation with 4 minutes left before the first governance call, then signs in again' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 480

            Invoke-RoleFlow -Session $flow.Session -Parameters @{ Justification = 'CID-2606'; TicketNumber = 'CHG-1'; TicketSystem = 'ITSM' }

            $session = $flow.Session
            $posted = @(Get-PostedBody)
            $posted.Count | Should -Be 2
            $posted.action | Should -Be @('selfDeactivate', 'selfActivate')
            $posted.roleDefinitionId | Should -Be @($script:TgaId, $script:TgaId)
            $posted.principalId | Should -Be @($script:PrincipalId, $script:PrincipalId)
            $posted[0].justification | Should -Be 'CID-2606'
            $posted[1].justification | Should -Be 'CID-2606'
            $posted[1].ticketInfo.ticketNumber | Should -Be 'CHG-1'
            $posted[1].ticketInfo.ticketSystem | Should -Be 'ITSM'
            @($posted[1].PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'

            # Vor der Erneuerung gibt es keinen Governance-Aufruf, und die PIM-Richtlinie liest das Skript nie.
            $lastPost = Get-MatchingCallIndex -UrlPattern 'roleAssignmentScheduleRequests' -Method POST -Last
            @(Get-GovernanceCall -Count $lastPost).Count | Should -Be 0
            $firstGovernance = Get-MatchingCallIndex -UrlPattern '/tenantGovernance/'
            $firstGovernance | Should -BeGreaterThan $lastPost
            @(Get-GovernanceCall).Count | Should -Be 1
            @($script:Calls | Where-Object { $_.Url -match 'policies|roleManagementPolic' }).Count | Should -Be 0

            # Die zweite Anmeldung folgt, obwohl das gehaltene Token die Rolle noch trägt, mit demselben Konto und der Rolle im Claim wids.
            $session.SignInCount | Should -Be 2
            $flow.Engine.Msal.Calls.Count | Should -Be 1
            $flow.Engine.Msal.Calls[0].RedirectUri | Should -BeExactly 'http://localhost'
            $flow.Engine.Stored.Count | Should -Be 1
            $session.Claims.Wids | Should -Contain $script:TgaId
            $session.Account | Should -Be "admin@$($_.ToLowerInvariant()).example.com"

            $session.RoleActivated | Should -BeTrue
            $session.RoleReady | Should -BeTrue
            $session.RoleSkippedByWhatIf | Should -BeFalse
            $session.ForbiddenRetryRemaining | Should -Be 0
            ([datetime] $session.RoleEndUtc).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(470))
            @($script:Calls | Where-Object { $_.TenantId -ne $flow.TenantId }).Count | Should -Be 0

            @($script:Logged | Where-Object { $_.Message -match '^Rolle erneuert: Restlaufzeit vorher [34] Minuten, aktiviert für 480 Minuten$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -eq 'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match "bereits aktiv, Restlaufzeit [34] Minuten \(gültig bis .*\); erforderlich sind mindestens 15 Minuten, die Rolle wird erneuert \(-RenewExpiringRole\)\.$" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Die Rolle '*' ist in * deaktiviert. Aktiviere sie über PIM ohne eigene Dauer (der Tenant legt sie fest)..." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Die Rolle * wurde erneuert; das gehaltene Token stammt aus der alten Aktivierung. Zweite Anmeldung:*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Rolle 'Tenant Governance Administrator' in *: erneuert; Restlaufzeit * Minuten*Anmeldungen: 2." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like '*wird verwendet*' }).Count | Should -Be 0
        }

        It '<_>: stops without -RenewExpiringRole, deactivates nothing and says to deactivate the role in the portal and run the script again' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 480

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session -NoRenew
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike "Die Rolle 'Tenant Governance Administrator' in '$($flow.Session.TenantFqdn)' ist aktiv und endet in [34] Minuten (erforderlich sind mindestens 15). Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole. *"
            $failure | Should -BeLike '*im Entra Admin Center*deaktivieren und das Skript erneut starten; es aktiviert die Rolle dann selbst*'
            $failure | Should -BeLike '*Es wurde nichts deaktiviert; der Tenant wird nicht weiterverarbeitet.'

            @(Get-PostedBody).Count | Should -Be 0
            $script:Deactivated | Should -BeFalse
            @(Get-GovernanceCall).Count | Should -Be 0
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like '*ohne -RenewExpiringRole wird sie nicht erneuert.' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like 'Aktivierungsdauer:*' }).Count | Should -Be 0
        }

        It 'stops under -WhatIf as well without -RenewExpiringRole: the real run would stop' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 480

            { Invoke-RoleFlow -Session $flow.Session -WhatIf -NoRenew } | Should -Throw -ExpectedMessage '*nur mit -RenewExpiringRole*'

            $flow.Session.RoleSkippedByWhatIf | Should -BeFalse
        }

        It 'names the reason that applies first: a permanent assignment and an activation that is too young are reported with or without -RenewExpiringRole' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4 -AssignmentType 'Assigned') -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $flow.Session -NoRenew } | Should -Throw -ExpectedMessage "*assignmentType 'Assigned'*erneuert nur PIM-Aktivierungen*"

            $young = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4 -StartedMinutes 2) -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $young.Session -NoRenew } | Should -Throw -ExpectedMessage '*Bitte noch 3 Minuten warten*'

            @(Get-PostedBody).Count | Should -Be 0
        }

        It 'does nothing with -RenewExpiringRole when the role is not active yet: an eligible role is activated, not deactivated' {
            $flow = New-RoleFlow -Kind Member -SecondTokenRoles @('TGA')
            Set-EligibleScenario -Extra @{ TenantDefaultMinutes = 480 }

            Invoke-RoleFlow -Session $flow.Session

            @(Get-PostedBody).action | Should -Be @('selfActivate')
            $script:Deactivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeTrue
        }

        It '<_>: does not renew a role with enough time left, with -RenewExpiringRole as well, and logs the remaining time instead of "wird verwendet"' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 60) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            @(Get-PostedBody).Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 1
            $flow.Session.SignInCount | Should -Be 1
            $flow.Session.RoleActivated | Should -BeFalse
            @($script:Logged | Where-Object { $_.Message -match "^Rolle 'Tenant Governance Administrator' ist in \S+ bereits aktiv, Restlaufzeit (59|60) Minuten \(gültig bis .+\)\.$" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like 'Rolle erneuert*' -or $_.Message -like '*wird verwendet*' }).Count | Should -Be 0
        }

        It 'keeps the margin at 15 minutes: <Minutes> minutes left are <Outcome>' -ForEach @(
            @{ Minutes = 16; Renews = $false; Outcome = 'enough' }
            @{ Minutes = 14; Renews = $true; Outcome = 'too little' }
        ) {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes $Minutes) -ActiveAfterActivation @(New-RenewedRole) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            (@(Get-PostedBody).Count -gt 0) | Should -Be $Renews
        }

        It 'does not renew an unbounded role (a permanent assignment) and says so' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes $null -AssignmentType 'Assigned') -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            @(Get-PostedBody).Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeTrue
            @($script:Logged | Where-Object { $_.Message -like "Rolle 'Tenant Governance Administrator' ist in * bereits aktiv, Restlaufzeit unbefristet." }).Count | Should -Be 1
        }

        It 'does not renew when another assignment of the role keeps it for hours' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4; New-ExpiringRole -EndMinutes 180) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            @(Get-PostedBody).Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'stops without deactivating when the activation started less than 5 minutes ago and says how long to wait' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4 -StartedMinutes 2) -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' in 'member.example.com' wurde erst vor 2 Minuten aktiviert*frühestens 5 Minuten*Bitte noch 3 Minuten warten*Es wurde nichts deaktiviert*"

            @(Get-PostedBody).Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 0
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
        }

        It 'stops for a permanent active assignment that ends soon: it is not a PIM activation (assignmentType Assigned)' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4 -AssignmentType 'Assigned') -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' in 'member.example.com' ist aktiv*direkt als aktiv zugewiesen (assignmentType 'Assigned')*erneuert nur PIM-Aktivierungen*Es wurde nichts deaktiviert*"

            @(Get-PostedBody).Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'stops when it cannot tell whether the assignment is a PIM activation (assignmentType missing)' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4 -AssignmentType $null) -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*nicht erkennbar (assignmentType leer)*'

            @(Get-PostedBody).Count | Should -Be 0
        }

        It 'stops under -WhatIf as well when the role may not be renewed' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4 -AssignmentType 'Assigned') -GovernanceStatus @(200)

            { Invoke-RoleFlow -Session $flow.Session -WhatIf } | Should -Throw -ExpectedMessage "*assignmentType 'Assigned'*"
        }

        It 'stops when selfDeactivate fails, leaves the role as it is and never activates' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole) -DeactivationError 'The request was rejected.'

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*Die PIM-Deaktivierung der Rolle 'Tenant Governance Administrator' ist fehlgeschlagen*The request was rejected*"

            @(Get-PostedBody).action | Should -Be @('selfDeactivate')
            $script:Deactivated | Should -BeFalse
            $script:Activated | Should -BeFalse
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
            @(Get-GovernanceCall).Count | Should -Be 0
        }

        It 'stops with "Rolle deaktiviert, Neuaktivierung fehlgeschlagen" when selfActivate is rejected by the ExpirationRule for the duration the operator gave' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 120 -MaximumMinutes 120

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session -DurationMinutes 600
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike 'Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle ''Tenant Governance Administrator'' in ''member.example.com'' wurde deaktiviert*'
            $failure | Should -BeLike '*ExpirationRule*Die angeforderte Dauer von 600 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig*'
            $failure.Contains("error.code='RoleAssignmentRequestPolicyValidationFailed', error.message='The following policy rules failed: [""ExpirationRule""]'") | Should -BeTrue
            $failure | Should -BeLike '*-RoleActivationDurationMinutes verringern oder weglassen*'
            $failure | Should -BeLike '*Die Rolle ist jetzt nicht mehr aktiv*Der Tenant wird nicht weiterverarbeitet*'
            $posted = @(Get-PostedBody)
            $posted.action | Should -Be @('selfDeactivate', 'selfActivate')
            $posted[1].scheduleInfo.expiration.duration | Should -Be 'PT10H'
            $script:Deactivated | Should -BeTrue
            $script:Activated | Should -BeFalse
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
            $flow.Engine.Stored.Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 0
        }

        It 'stops with "Rolle deaktiviert, Neuaktivierung fehlgeschlagen" and the request for a duration when the tenant requires one and the operator gave none' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -DurationRefusal 'The following policy rules failed: ["ExpirationRule"]'

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeLike 'Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle ''Tenant Governance Administrator'' in ''member.example.com'' wurde deaktiviert, die erneute Aktivierung scheiterte aber: Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben. *'
            $failure | Should -BeLike '*Die Rolle ist jetzt nicht mehr aktiv*Der Tenant wird nicht weiterverarbeitet*'
            $posted = @(Get-PostedBody)
            $posted.action | Should -Be @('selfDeactivate', 'selfActivate')
            @($posted[1].PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'
            $script:Deactivated | Should -BeTrue
            $script:Activated | Should -BeFalse
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Engine.Stored.Count | Should -Be 0
        }

        It 'renews the same tenant when the operator gave a duration: -RenewExpiringRole with -RoleActivationDurationMinutes avoids that failure' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -DurationRefusal 'ExpirationRule' -TenantDefaultMinutes 480

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 90

            $posted = @(Get-PostedBody)
            $posted.action | Should -Be @('selfDeactivate', 'selfActivate')
            $posted[1].scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'waits until the active assignment is gone before it activates' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole) -DeactivationLagReads 2

            Invoke-RoleFlow -Session $flow.Session

            $script:Sleeps | Should -Be @(2, 4)
            @(Get-PostedBody).action | Should -Be @('selfDeactivate', 'selfActivate')
            $secondPost = Get-MatchingCallIndex -UrlPattern 'roleAssignmentScheduleRequests' -Method POST -Last
            # Zwischen den beiden Schreibzugriffen liest das Skript die Zuweisungen, bis sie verschwunden sind.
            $firstPost = Get-MatchingCallIndex -UrlPattern 'roleAssignmentScheduleRequests' -Method POST
            @($script:Calls[$firstPost..$secondPost] | Where-Object { $_.Url -match 'roleAssignmentScheduleInstances' }).Count | Should -Be 3
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'does not activate when the assignment does not disappear in time' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole) -DeactivationIneffective

            { Invoke-RoleFlow -Session $flow.Session -ActivationTimeoutSeconds 0 } |
                Should -Throw -ExpectedMessage '*Zeitüberschreitung nach der PIM-Deaktivierung*Es wurde nicht neu aktiviert*'

            @(Get-PostedBody).action | Should -Be @('selfDeactivate')
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'uses the operator value for the renewal and says so' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole -Minutes 90)

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 90

            @(Get-PostedBody)[1].scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
            @($script:Logged | Where-Object { $_.Message -eq 'Aktivierungsdauer: 90 Minuten (Vorgabe des Operators)' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match '^Rolle erneuert: Restlaufzeit vorher [34] Minuten, aktiviert für 90 Minuten$' }).Count | Should -Be 1
        }

        It 'sends the operator value for the renewal as it is: the tenant, not the script, decides whether it is too long' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 120 -MaximumMinutes 120

            Invoke-RoleFlow -Session $flow.Session -DurationMinutes 120

            @(Get-PostedBody)[1].scheduleInfo.expiration.duration | Should -Be 'PT2H'
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -match '^Rolle erneuert: Restlaufzeit vorher [34] Minuten, aktiviert für 120 Minuten$' }).Count | Should -Be 1
        }

        It 'refuses an operator value of 15 minutes or less before it deactivates anything' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole)

            { Invoke-RoleFlow -Session $flow.Session -DurationMinutes 15 } |
                Should -Throw -ExpectedMessage '*vorgegebene Aktivierungsdauer von 15 Minuten*genügt nicht*weder aktiviert noch deaktiviert*'

            @(Get-PostedBody).Count | Should -Be 0
            $script:Deactivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'replaces a held token that is about to expire: the renewal is followed by a fresh token' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA') -Expires ([datetime]::UtcNow.AddMinutes(6))
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleReady | Should -BeTrue
            ([datetime] $flow.Session.Claims.Expires).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(50))
        }

        It 'retries a 403 of the first governance read after the renewal once, like after an activation' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            $script:Sleeps | Should -Be @(4)
            @(Get-GovernanceCall).Count | Should -Be 2
            $flow.Session.ForbiddenRetryRemaining | Should -Be 0
            $flow.Session.RoleReady | Should -BeTrue
        }

        It 'stops when the role is missing in the new token, and remembers the renewal' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @()
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*'Tenant Governance Administrator' fehlt auch nach der zweiten Anmeldung im Claim wids*"

            $flow.Session.RoleActivated | Should -BeTrue
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Engine.Stored.Count | Should -Be 0
        }

        It 'stops when the second sign-in after the renewal is with another account, and stores nothing' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA') -SecondTokenAccount 'other@member.example.com'
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -ActiveAfterActivation @(New-RenewedRole)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*als 'other@member.example.com'*dasselbe Konto 'admin@member.example.com'*"

            $flow.Engine.Stored.Count | Should -Be 0
            $flow.Session.RoleActivated | Should -BeTrue
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'renews the Global Administrator fallback role and warns once' {
            $flow = New-RoleFlow -Kind Member -Held @('GA') -SecondTokenRoles @('GA')
            Set-RoleScenario -Active @(New-ExpiringRole -Role GA -EndMinutes 4) -TenantDefaultMinutes 480

            Invoke-RoleFlow -Session $flow.Session

            $session = $flow.Session
            $session.RoleName | Should -Be $script:GaName
            $session.RoleActivated | Should -BeTrue
            $session.RoleReady | Should -BeTrue
            $session.SignInCount | Should -Be 2
            $posted = @(Get-PostedBody)
            $posted.action | Should -Be @('selfDeactivate', 'selfActivate')
            $posted.roleDefinitionId | Should -Be @($script:GaId, $script:GaId)
            @($posted[1].PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Message | Should -BeLike "*Rückfall auf 'Global Administrator'*ist bereits aktiv, Restlaufzeit * Minuten, und wird erneuert; die Rolle ist weitreichender*"
            @($script:Logged | Where-Object { $_.Message -match '^Rolle erneuert: Restlaufzeit vorher [34] Minuten, aktiviert für 480 Minuten$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "Rolle 'Global Administrator' in *: erneuert; Restlaufzeit*" }).Count | Should -Be 1
        }

        It 'stops the Global Administrator fallback role without -RenewExpiringRole, warns once and says so' {
            $flow = New-RoleFlow -Kind Member -Held @('GA') -SecondTokenRoles @('GA')
            Set-RoleScenario -Active @(New-ExpiringRole -Role GA -EndMinutes 4) -TenantDefaultMinutes 480

            { Invoke-RoleFlow -Session $flow.Session -NoRenew } |
                Should -Throw -ExpectedMessage "*Die Rolle 'Global Administrator' in 'member.example.com' ist aktiv und endet in [34] Minuten*nur mit -RenewExpiringRole*"

            @(Get-PostedBody).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Message | Should -Not -BeLike '*und wird erneuert*'
        }

        It '<_>: under -WhatIf only logs what would be done: no write, no second sign-in, no governance call' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 480

            Invoke-RoleFlow -Session $flow.Session -WhatIf

            @($script:Calls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @(Get-GovernanceCall).Count | Should -Be 0
            @($script:Calls | Where-Object { $_.Url -match 'policies|roleManagementPolic' }).Count | Should -Be 0
            $script:Deactivated | Should -BeFalse
            $flow.Session.RoleSkippedByWhatIf | Should -BeTrue
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.SignInCount | Should -Be 1
            $flow.Engine.Msal.Calls.Count | Should -Be 0
            $flow.Session.RoleName | Should -Be $script:TgaName
            $flow.Session.RolePlan | Should -Match '^ist aktiv, hat aber nur noch [34] Minuten Restlaufzeit, und würde deaktiviert und ohne eigene Dauer \(der Tenant legt sie fest\) neu aktiviert$'
            @($script:Logged | Where-Object { $_.Message -match "^WhatIf: Die Rolle 'Tenant Governance Administrator' in \S+ ist aktiv, hat aber nur noch [34] Minuten Restlaufzeit, und würde deaktiviert und ohne eigene Dauer \(der Tenant legt sie fest\) neu aktiviert\.$" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like 'Rolle erneuert*' }).Count | Should -Be 0
        }

        It '<_>: under -WhatIf names the duration the operator gave for the re-activation' -ForEach @('Master', 'Member') {
            $flow = New-RoleFlow -Kind $_ -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 4) -TenantDefaultMinutes 480

            Invoke-RoleFlow -Session $flow.Session -WhatIf -DurationMinutes 90

            @($script:Calls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $flow.Session.RolePlan | Should -Match '^ist aktiv, hat aber nur noch [34] Minuten Restlaufzeit, und würde deaktiviert und für 90 Minuten neu aktiviert$'
        }
    }

    Context 'a Master account in a Member (delegation, GDAP): the role comes from the claim wids, not from PIM' {
        BeforeAll {
            # Die Rollen-IDs, die die Master-Sitzung aus ihren Abfragen gemerkt hat.
            function Set-MasterRoleIds {
                param([string[]] $Role = @('TGA', 'GA'))

                $script:GovernanceRoleIds = @{}

                foreach ($key in $Role) {
                    $definition = Get-TestRole -Key $key
                    Register-GovernanceRoleId -Name $definition.Name -Id $definition.Id
                }
            }

            function Get-PimCall {
                return @($script:Calls | Where-Object { $_.Url -match '/v1\.0/me\?|roleAssignmentSchedule|roleEligibilitySchedule' -or $_.Method -ne 'GET' })
            }

            $script:NoUserObjectStop = 'Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im Token. Gruppenmitgliedschaft im Master und die Rolle im Template prüfen.'
        }

        BeforeEach {
            $script:Logged = [System.Collections.Generic.List[object]]::new()
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
            Set-MasterRoleIds
            Set-RoleScenario -GovernanceStatus @(200)
        }

        It 'uses Tenant Governance Administrator from wids: no /me, no PIM call, no activation, no second sign-in, no role end' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId

            Invoke-RoleFlow -Session $flow.Session

            $session = $flow.Session
            $session.RoleName | Should -Be $script:TgaName
            $session.RoleDefinitionId | Should -Be $script:TgaId
            $session.RoleActivated | Should -BeFalse
            $session.RoleDelegated | Should -BeTrue
            $session.RoleEndUtc | Should -BeNullOrEmpty
            $session.RoleReady | Should -BeTrue
            $session.SignInCount | Should -Be 1
            $session.ForbiddenRetryRemaining | Should -Be 0
            $flow.Engine.Msal.Calls.Count | Should -Be 0
            $flow.Engine.Stored.Count | Should -Be 0

            Get-PimCall | Should -BeNullOrEmpty
            $script:Calls.Count | Should -Be 1
            $script:Calls[0].Method | Should -Be 'GET'
            $script:Calls[0].Url | Should -Match 'governanceInvitations\?\$filter='
            $script:Calls[0].TenantId | Should -Be $script:MemberId
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
        }

        It 'logs the source and the remaining time of the token in the agreed wording' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId

            Invoke-RoleFlow -Session $flow.Session

            $lines = @($script:Logged | ForEach-Object { $_.Message })
            @($lines | Where-Object { $_ -match '^Rolle über Delegation im Token, Restlaufzeit (59|60) Minuten \(begrenzt durch: Token\)$' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq "Das Konto 'admin@member.example.com' stammt aus dem Master-Tenant $script:MasterId (Claim idp) und meldet sich in 'member.example.com' per Delegation an. Das Token enthält die Rolle 'Tenant Governance Administrator' (Claim wids): PIM wird nicht abgefragt, nichts aktiviert, und es folgt keine zweite Anmeldung." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq "Governance-Lesezugriff in 'member.example.com': HTTP 200." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -like '*bereits aktiv*' -or $_ -like '*aktiviert*; Restlaufzeit*' }).Count | Should -Be 0
        }

        It 'shows the delegation and the remaining time on one console line and keeps the long lines for the log file' {
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message; Symbol = $Symbol; Detail = [bool] $Detail }) }
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId

            Invoke-RoleFlow -Session $flow.Session

            $visible = @($script:Logged | Where-Object { -not $_.Detail })
            @($visible | Where-Object { $_.Symbol -eq 'Done' -and $_.Message -match "^Rolle 'Tenant Governance Administrator' \(Delegation\): Restlaufzeit (59|60) min \(begrenzt durch: Token\)$" }).Count | Should -Be 1
            @($visible | Where-Object { $_.Message -match '^Rolle über Delegation im Token|^Das Konto .* per Delegation an|^Rollen-IDs im Token|^Governance-Lesezugriff' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Detail -and $_.Message -match '^Rolle über Delegation im Token, Restlaufzeit (59|60) Minuten \(begrenzt durch: Token\)$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Detail -and $_.Message -like 'Rollen-IDs im Token (Claim wids)*' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Detail -and $_.Message -eq "Governance-Lesezugriff in 'member.example.com': HTTP 200." }).Count | Should -Be 1
        }

        It 'counts the remaining time from the token (exp) alone: <Minutes> minutes' -ForEach @(@{ Minutes = 25 }, @{ Minutes = 90 }) {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId -Expires ([datetime]::UtcNow.AddMinutes($Minutes))

            Invoke-RoleFlow -Session $flow.Session

            $expected = "^Rolle über Delegation im Token, Restlaufzeit ($($Minutes - 1)|$Minutes) Minuten \(begrenzt durch: Token\)$"
            @($script:Logged | Where-Object { $_.Message -match $expected }).Count | Should -Be 1
        }

        It 'stops with the 15-minute rule before any call when the token ends within 15 minutes' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId -Expires ([datetime]::UtcNow.AddMinutes(10))

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*Restlaufzeit*Member 'member.example.com'*nur * Minuten*mindestens 15*durch: Token*Rolle über Delegation im Token (ohne eigenes Ende)*"

            $script:Calls.Count | Should -Be 0
            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'uses Global Administrator from wids with one WARNING when Tenant Governance Administrator is not in the token' {
            $flow = New-RoleFlow -Kind Member -Held @('GA') -HomeTenantId $script:MasterId

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:GaName
            $flow.Session.RoleDefinitionId | Should -Be $script:GaId
            $flow.Session.RoleDelegated | Should -BeTrue
            $flow.Session.RoleActivated | Should -BeFalse
            Get-PimCall | Should -BeNullOrEmpty
            $flow.Engine.Msal.Calls.Count | Should -Be 0

            $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
            $warnings.Count | Should -Be 1
            $warnings[0].Message | Should -Be "Rückfall auf 'Global Administrator' in 'member.example.com': Das Token enthält 'Tenant Governance Administrator' nicht (Claim wids), aber 'Global Administrator'. Die Rolle gilt über Delegation; sie ist weitreichender als für den Handshake nötig."
            @($script:Logged | Where-Object { $_.Message -match '^Rolle über Delegation im Token, Restlaufzeit' }).Count | Should -Be 1
        }

        It 'keeps the fixed order when both roles are in the token: Tenant Governance Administrator, no WARNING' {
            $flow = New-RoleFlow -Kind Member -Held @('GA', 'TGA') -HomeTenantId $script:MasterId

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:TgaName
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
        }

        It 'logs the role IDs found in wids and the IDs the Master session knows' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId
            $flow.Session.Claims.Wids = @('158c047a-c907-4556-b7ef-446551a6b5f7', $script:TgaId)

            Invoke-RoleFlow -Session $flow.Session

            $expected = "Rollen-IDs im Token (Claim wids) von 'admin@member.example.com' in 'member.example.com': 158c047a-c907-4556-b7ef-446551a6b5f7, $script:TgaId. Gesuchte Rollen laut Master-Sitzung: Tenant Governance Administrator = $script:TgaId; Global Administrator = $script:GaId."
            @($script:Logged | Where-Object { $_.Message -eq $expected }).Count | Should -Be 1
        }

        It 'stops with the agreed message and logs the role IDs in wids when neither role is in the token and PIM refuses the account' {
            $flow = New-RoleFlow -Kind Member -Held @() -HomeTenantId $script:MasterId
            $flow.Session.Claims.Wids = @('158c047a-c907-4556-b7ef-446551a6b5f7')
            Set-RoleScenario -NoUserObject

            $failure = $null

            try {
                Invoke-RoleFlow -Session $flow.Session
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -BeExactly $script:NoUserObjectStop
            $flow.Session.RoleReady | Should -BeFalse
            $flow.Session.RoleDelegated | Should -BeFalse
            $flow.Engine.Msal.Calls.Count | Should -Be 0

            # Nur der eine abgelehnte Aufruf; weder eine Aktivierung noch ein Governance-Aufruf.
            $script:Calls.Count | Should -Be 1
            $script:Calls[0].Url | Should -Match '/v1\.0/me\?'
            @($script:Logged | Where-Object { $_.Message -like "Rollen-IDs im Token (Claim wids) von 'admin@member.example.com' in 'member.example.com': 158c047a-c907-4556-b7ef-446551a6b5f7. *" }).Count | Should -Be 1
        }

        It 'stops the same way when the token holds a role whose ID the Master session never learned' {
            Set-MasterRoleIds -Role @('TGA')
            $flow = New-RoleFlow -Kind Member -Held @('GA') -HomeTenantId $script:MasterId
            Set-RoleScenario -NoUserObject

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage $script:NoUserObjectStop

            $flow.Session.RoleDelegated | Should -BeFalse
            @($script:Logged | Where-Object { $_.Message -like "*Rollen-IDs im Token*$script:GaId.*Global Administrator = nicht aus der Master-Sitzung ermittelt*" }).Count | Should -Be 1
        }

        It 'uses the role in the token after the HTTP 400 when the token carries no idp (the claim did not mark the account as foreign)' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -NoUserObject -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:TgaName
            $flow.Session.RoleDelegated | Should -BeTrue
            $flow.Session.RoleActivated | Should -BeFalse
            $flow.Session.RoleReady | Should -BeTrue
            $flow.Session.SignInCount | Should -Be 1
            $flow.Engine.Msal.Calls.Count | Should -Be 0

            # Der eine abgelehnte Aufruf, danach nur der Lesezugriff auf die Governance-API.
            $script:Calls.Count | Should -Be 2
            $script:Calls[0].Url | Should -Match '/v1\.0/me\?'
            $script:Calls[1].Url | Should -Match '/tenantGovernance/'
            @($script:Logged | Where-Object { $_.Message -like "Graph lehnt die PIM-Abfrage in 'member.example.com' mit HTTP 400 ab:*Benutzerobjekt*Claim wids*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match '^Rolle über Delegation im Token, Restlaufzeit' }).Count | Should -Be 1
        }

        It 'warns about Global Administrator on this fallback path too' {
            $flow = New-RoleFlow -Kind Member -Held @('GA')
            Set-RoleScenario -NoUserObject -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:GaName
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "Rückfall auf 'Global Administrator'*" }).Count | Should -Be 1
        }

        It 'does not take another HTTP 400 for a missing user object' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId ''
            Mock Get-SignedInPrincipalId { throw (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'Etwas anderes ist ungültig.') }

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*400*'
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'ERROR' -and $Message -like "*PIM-Rollen in 'member.example.com'*fehlgeschlagen*Etwas anderes ist ungültig*"
            }

            $flow.Session.RoleDelegated | Should -BeFalse
        }

        It 'keeps the path through PIM for a Member account with a user object, even when the role is already in the token (and then counts the role end)' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:TgaName
            $flow.Session.RoleDelegated | Should -BeFalse
            $flow.Session.RoleEndUtc | Should -Not -BeNullOrEmpty
            @($script:Calls | Where-Object { $_.Url -match '/v1\.0/me\?' }).Count | Should -Be 1
            @($script:Calls | Where-Object { $_.Url -match 'roleAssignmentScheduleInstances' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match "^Rolle 'Tenant Governance Administrator' ist in member\.example\.com bereits aktiv, Restlaufzeit " }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like '*Delegation*' }).Count | Should -Be 0
        }

        It 'does not let the role in the token override the role end of a Member account with a user object' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 5)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole*"

            $flow.Session.RoleDelegated | Should -BeFalse
            @($script:Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 0
        }

        It 'keeps the path through PIM for a guest that is not from the Master, with the role already in the token: <Why>' -ForEach @(
            @{ Why = 'a guest of a third tenant'; HomeTenant = '00000000-0000-0000-0000-0000000000c3' }
            @{ Why = 'a Microsoft account (idp without a tenant)'; HomeTenant = '' }
        ) {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId
            $flow.Session.Claims.HomeTenantId = $HomeTenant
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 5)

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage "*Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole*"

            $flow.Session.RoleDelegated | Should -BeFalse
            @($script:Calls | Where-Object { $_.Url -match '/v1\.0/me\?' }).Count | Should -Be 1
        }

        It 'treats a guest of the Master with a user object and the role in the token like a Master account: the token cannot tell them apart, so there is no role end and no renewal' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId
            Set-RoleScenario -Active @(New-ExpiringRole -EndMinutes 5) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleDelegated | Should -BeTrue
            $flow.Session.RoleEndUtc | Should -BeNullOrEmpty
            Get-PimCall | Should -BeNullOrEmpty
        }

        It 'keeps the path through PIM for a foreign account that has a user object and no role in the token (a guest): it activates as before' {
            $flow = New-RoleFlow -Kind Member -Held @() -SecondTokenRoles @('TGA') -HomeTenantId $script:MasterId
            Set-EligibleScenario

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleName | Should -Be $script:TgaName
            $flow.Session.RoleDelegated | Should -BeFalse
            $flow.Session.RoleActivated | Should -BeTrue
            $flow.Session.SignInCount | Should -Be 2
            @($script:Calls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1
        }

        It 'never takes this path in the Master, not even for a foreign account with the role in the token' {
            $flow = New-RoleFlow -Kind Master -Held @('TGA') -HomeTenantId $script:MemberId
            # Selbst wenn die Sitzung den Tenant des Kontos als Master führte, gilt die Regel im Master nie.
            $flow.Session.ForbiddenTenantId = $script:MemberId
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(200)

            Invoke-RoleFlow -Session $flow.Session

            $flow.Session.RoleDelegated | Should -BeFalse
            @($script:Calls | Where-Object { $_.Url -match '/v1\.0/me\?' }).Count | Should -Be 1
            $flow.Session.RoleEndUtc | Should -Not -BeNullOrEmpty
        }

        It 'leaves the Master alone on the HTTP 400 too: it is a failed PIM check there, not a delegated administrator' {
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            Set-RoleScenario -NoUserObject

            { Invoke-RoleFlow -Session $flow.Session } |
                Should -Throw -ExpectedMessage '*400*'
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'ERROR' -and $Message -like "*PIM-Rollen in 'master.example.com'*fehlgeschlagen*Current authenticated context is not valid*"
            }

            $flow.Session.RoleDelegated | Should -BeFalse
        }

        It 'stops with the hint and the HTTP error when the governance API refuses the role from the token' {
            $flow = New-RoleFlow -Kind Member -Held @('GA') -HomeTenantId $script:MasterId
            Set-RoleScenario -GovernanceStatus @(403)

            $caught = $null

            try { Invoke-RoleFlow -Session $flow.Session } catch { $caught = $_ }

            $caught.Exception.Data['GovernanceFriendlyMessage'] |
                Should -BeLike "*Governance-Lesezugriff*member.example.com*Global Administrator*Delegation*fehlgeschlagen*HTTP 403*"
            $caught.Exception.Data['GraphStatusCode'] | Should -Be 403

            $flow.Session.RoleReady | Should -BeFalse
            $script:Calls.Count | Should -Be 1
            Get-PimCall | Should -BeNullOrEmpty
        }

        It 'behaves the same under -WhatIf: the single read and no PIM call, and the Member is not planned only' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId

            Invoke-RoleFlow -Session $flow.Session -WhatIf

            $flow.Session.RoleReady | Should -BeTrue
            $flow.Session.RoleSkippedByWhatIf | Should -BeFalse
            $flow.Session.RoleDelegated | Should -BeTrue
            $script:Calls.Count | Should -Be 1
            Get-PimCall | Should -BeNullOrEmpty
        }

        It 'learns the role IDs from the lookups of the Master session: both roles by display name, active and eligible' {
            $script:GovernanceRoleIds = @{}
            $flow = New-RoleFlow -Kind Master -Held @('TGA') -SecondTokenRoles @('TGA')
            Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA', 'GA')) -ActiveAfterActivation @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403, 200)

            Invoke-RoleFlow -Session $flow.Session

            $script:GovernanceRoleIds.Count | Should -Be 2
            $script:GovernanceRoleIds['Tenant Governance Administrator'] | Should -Be $script:TgaId
            $script:GovernanceRoleIds['Global Administrator'] | Should -Be $script:GaId
        }

        It 'learns the role IDs of the active roles as well' {
            $script:GovernanceRoleIds = @{}
            $flow = New-RoleFlow -Kind Master -Held @('GA') -SecondTokenRoles @('TGA')
            $setup = @{
                Active                = @(New-TestRoleInstances -Role @('GA'))
                Eligible              = @(New-TestRoleInstances -Role @('TGA'))
                ActiveAfterActivation = @(New-TestRoleInstances -Role @('TGA'))
                GovernanceStatus      = @(200, 200)
            }
            Set-RoleScenario @setup

            Invoke-RoleFlow -Session $flow.Session

            $script:GovernanceRoleIds.Count | Should -Be 2
            $script:GovernanceRoleIds['Global Administrator'] | Should -Be $script:GaId
            $script:GovernanceRoleIds['Tenant Governance Administrator'] | Should -Be $script:TgaId
        }

        It 'learns only what the lookups show: with Tenant Governance Administrator active the eligible roles are not read, so Global Administrator stays unknown' {
            $script:GovernanceRoleIds = @{}
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA'))

            Invoke-RoleFlow -Session $flow.Session

            $script:GovernanceRoleIds.Keys | Should -Be @('Tenant Governance Administrator')
        }

        It 'does not learn role IDs from the lookups of a Member' {
            $script:GovernanceRoleIds = @{}
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA', 'GA'))

            Invoke-RoleFlow -Session $flow.Session

            $script:GovernanceRoleIds.Count | Should -Be 0
        }
    }

    Context 'the role for terminating a relationship (Resolve-TerminationPrerequisite, Complete-TerminationRole): Relationship Administrator, else Global Administrator, never Tenant Governance Administrator' {
        BeforeAll {
            # Die Rollen-IDs, die die Master-Sitzung aus ihren Abfragen gemerkt hat (alle drei Rollen).
            function Set-TerminationRoleIds {
                param([string[]] $Role = @('TGA', 'GA', 'RA'))

                $script:GovernanceRoleIds = @{}

                foreach ($key in $Role) {
                    $definition = Get-TestRole -Key $key
                    Register-GovernanceRoleId -Name $definition.Name -Id $definition.Id
                }
            }

            function Get-RolePost {
                return @($script:Calls | Where-Object { $_.Method -eq 'POST' } | ForEach-Object { ($_.Body | ConvertFrom-Json).roleDefinitionId })
            }

            function Get-PimOrMeCall {
                return @($script:Calls | Where-Object { $_.Url -match '/v1\.0/me\?|roleAssignmentSchedule|roleEligibilitySchedule' -or $_.Method -ne 'GET' })
            }

            function Get-LoggedWarning {
                return @($script:Logged | Where-Object { $_.Level -eq 'WARN' } | ForEach-Object { $_.Message })
            }

            # Die Prüfung der Phase BEENDEN vor der ersten Frage, in der Member-Sitzung; -Renew steht für -RenewExpiringRole.
            function Invoke-TerminationPrerequisite {
                param(
                    [Parameter(Mandatory)]
                    [object] $Session,

                    [switch] $Renew
                )

                $script:PrerequisiteSession = $Session
                $script:PrerequisiteRenew = [bool] $Renew

                return Use-GovernanceSession -Session $Session -ScriptBlock {
                    Resolve-TerminationPrerequisite -Session $script:PrerequisiteSession -RenewExpiringRole:$script:PrerequisiteRenew
                }
            }

            # Der aufgeschobene Schritt nach der ersten richtig getippten Bestätigung.
            function Invoke-TerminationCompletion {
                param(
                    [Parameter(Mandatory)]
                    [object] $Session,

                    [Parameter(Mandatory)]
                    [object] $Pending
                )

                $script:CompletionSession = $Session
                $script:CompletionPending = $Pending

                return Use-GovernanceSession -Session $Session -ScriptBlock {
                    Complete-TerminationRole -Session $script:CompletionSession -Pending $script:CompletionPending -ActivationTimeoutSeconds 5
                }
            }

            # Das Token der nächsten interaktiven Anmeldung: dasselbe Konto, die angegebenen Rollen und der Scope zum Beenden.
            function Set-NextToken {
                param(
                    [Parameter(Mandatory)]
                    [object] $Flow,

                    [string[]] $Role = @()
                )

                $wids = @($Role | ForEach-Object { (Get-TestRole -Key $_).Id })
                $scopes = @($script:MemberRequiredScopes) + @($script:TerminationScope)
                $Flow.Engine.Msal.Token = New-SignInToken -TenantId $Flow.TenantId -Account $Flow.Session.Account -Scopes $scopes -Wids $wids
            }
        }

        BeforeEach {
            $script:Logged = [System.Collections.Generic.List[object]]::new()
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
            Set-TerminationRoleIds
            Set-RoleScenario -GovernanceStatus @(200)
        }

        Context 'delegation: the roles come from wids' {
            It 'takes Tenant Governance Relationship Administrator from wids: no PIM call, no activation, no second sign-in, and the session role stays' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -BeTrue
                @($prerequisite.Missing).Count | Should -Be 0
                $prerequisite.Pending | Should -BeNullOrEmpty
                $session = $flow.Session
                $session.RoleName | Should -Be $script:TgaName
                $session.TerminationRoleName | Should -Be $script:RaName
                $session.TerminationRoleDefinitionId | Should -Be $script:RaId
                $session.TerminationRoleDelegated | Should -BeTrue
                $session.TerminationRoleActivated | Should -BeFalse
                $session.TerminationRoleReady | Should -BeTrue
                $session.TerminationRoleProblem | Should -Be ''
                $session.SignInCount | Should -Be 1
                $flow.Engine.Msal.Calls.Count | Should -Be 0
                Get-PimOrMeCall | Should -BeNullOrEmpty
                @(Get-LoggedWarning).Count | Should -Be 0
                @($script:Logged | Where-Object { $_.Message -like "Rolle zum Beenden über Delegation im Token: '$script:RaName' (Claim wids) für das Konto 'admin@member.example.com' in 'member.example.com'*keine zweite Anmeldung." }).Count | Should -Be 1
            }

            It 'shows both roles in RoleUsed, each with the delegation suffix' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session
                Invoke-TerminationPrerequisite -Session $flow.Session | Out-Null

                Get-RoleUsedText -Session $flow.Session | Should -Be "$script:TgaName (Delegation); Beenden: $script:RaName (Delegation)"
            }

            It 'resolves no termination role during the role resolution: only the BEENDEN phase checks it' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session

                $flow.Session.TerminationRoleName | Should -Be ''
                $flow.Session.TerminationRoleReady | Should -BeFalse
                Get-RoleUsedText -Session $flow.Session | Should -Be "$script:TgaName (Delegation)"
            }

            It 'uses Global Administrator with a WARNING when only Global Administrator is in the token for terminating' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'GA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -BeTrue
                $flow.Session.RoleName | Should -Be $script:TgaName
                $flow.Session.TerminationRoleName | Should -Be $script:GaName
                $flow.Session.TerminationRoleDelegated | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeTrue
                $warnings = @(Get-LoggedWarning)
                $warnings.Count | Should -Be 1
                $warnings[0] | Should -BeExactly "Rückfall auf 'Global Administrator' zum Beenden in 'member.example.com': Das Token enthält 'Tenant Governance Relationship Administrator' nicht (Claim wids), aber 'Global Administrator'. Die Rolle gilt über Delegation; sie ist weitreichender als zum Beenden einer Beziehung nötig."
                Get-PimOrMeCall | Should -BeNullOrEmpty
            }

            It 'keeps the fixed order when both are in the token: Relationship Administrator, no WARNING' {
                $flow = New-RoleFlow -Kind Member -Held @('GA', 'TGA', 'RA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session
                Invoke-TerminationPrerequisite -Session $flow.Session | Out-Null

                $flow.Session.TerminationRoleName | Should -Be $script:RaName
                @(Get-LoggedWarning).Count | Should -Be 0
            }

            It 'does not accept Tenant Governance Administrator for terminating: the missing role names both roles, the role IDs of the token are logged, and the Member role is ready' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $expected = "Rolle 'Tenant Governance Relationship Administrator' (ersatzweise 'Global Administrator'; 'Tenant Governance Administrator' genügt nicht) im Token (Claim wids)"
                $prerequisite.Ready | Should -BeFalse
                @($prerequisite.Missing).Count | Should -Be 1
                @($prerequisite.Missing)[0] | Should -BeExactly $expected
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.RoleName | Should -Be $script:TgaName
                $flow.Session.TerminationRoleReady | Should -BeFalse
                $flow.Session.TerminationRoleName | Should -Be ''
                $flow.Session.TerminationRoleProblem | Should -BeExactly $expected
                # Die Prüfung selbst warnt nicht: Die Phase BEENDEN gibt genau eine gesammelte Meldung mit Tenant und Konto aus.
                @(Get-LoggedWarning).Count | Should -Be 0
                # Die Rollen-IDs im Token stehen einmal im Log, aus der Rollenauflösung des Members (Detailzeile).
                $idLine = "Rollen-IDs im Token (Claim wids) von 'admin@member.example.com' in 'member.example.com': $script:TgaId. Gesuchte Rollen laut Master-Sitzung: Tenant Governance Administrator = $script:TgaId; Global Administrator = $script:GaId."
                @($script:Logged | Where-Object { $_.Message -eq $idLine }).Count | Should -Be 1
                Get-PimOrMeCall | Should -BeNullOrEmpty
            }

            It 'names a role ID the Master session never learned instead of guessing' {
                Set-TerminationRoleIds -Role @('TGA', 'GA')
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -HomeTenantId $script:MasterId -ExtraScopes $script:TerminationScope

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                # Die ID im Token wird nicht als Relationship Administrator erraten: Die Meldung nennt die unbekannte Rollen-ID.
                $prerequisite.Ready | Should -BeFalse
                @($prerequisite.Missing).Count | Should -Be 1
                @($prerequisite.Missing)[0] | Should -BeLike "*; Die Rollen-ID von 'Tenant Governance Relationship Administrator' ist aus den Abfragen der Master-Sitzung nicht bekannt*lässt sich daher nicht prüfen"
                $flow.Session.TerminationRoleProblem | Should -BeExactly @($prerequisite.Missing)[0]
                $flow.Session.TerminationRoleReady | Should -BeFalse
                $flow.Session.TerminationRoleName | Should -Be ''
            }

            It 'also resolves the termination role on the path after the HTTP 400 for a missing user object' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -NoUserObject -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                Invoke-TerminationPrerequisite -Session $flow.Session | Out-Null

                $flow.Session.RoleDelegated | Should -BeTrue
                $flow.Session.TerminationRoleName | Should -Be $script:RaName
                $flow.Session.TerminationRoleDelegated | Should -BeTrue
                $flow.Engine.Msal.Calls.Count | Should -Be 0
                # Nur der abgelehnte Aufruf und der Lesezugriff auf die Governance-API; die Prüfung zum Beenden ruft nichts auf.
                $script:Calls.Count | Should -Be 2
            }
        }

        Context 'a Member account with a user object: PIM' {
            It 'keeps termination role cardinality stable with <Name>' -ForEach @(
                @{ Name = 'zero active and zero eligible'; ActiveCount = 0; EligibleCount = 0; Ready = $false; Pending = $false }
                @{ Name = 'zero active and one eligible'; ActiveCount = 0; EligibleCount = 1; Ready = $true; Pending = $true }
                @{ Name = 'zero active and several eligible'; ActiveCount = 0; EligibleCount = 2; Ready = $true; Pending = $true }
                @{ Name = 'one active and zero eligible'; ActiveCount = 1; EligibleCount = 0; Ready = $true; Pending = $false }
                @{ Name = 'several active and zero eligible'; ActiveCount = 2; EligibleCount = 0; Ready = $true; Pending = $false }
            ) {
                $held = @('TGA')
                $active = @(New-TestRoleInstances -Role @('TGA'))
                $eligible = @()

                for ($index = 0; $index -lt $ActiveCount; $index++) {
                    $active += New-TestInstance -RoleName $script:RaName -RoleId $script:RaId -End ([datetime]::UtcNow.AddHours(1 + $index))
                }

                for ($index = 0; $index -lt $EligibleCount; $index++) {
                    $eligible += New-TestInstance -RoleName $script:RaName -RoleId $script:RaId -End ([datetime]::UtcNow.AddHours(2 + $index))
                }

                if ($ActiveCount -gt 0) {
                    $held += 'RA'
                }

                $flow = New-RoleFlow -Kind Member -Held $held -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active $active -Eligible $eligible -GovernanceStatus @(200) -ScalarPimValue

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -Be $Ready

                if ($Pending) {
                    $prerequisite.Pending.Action | Should -Be 'Activate'
                    ($prerequisite.Pending.Plan.ActiveEntries -is [object[]]) | Should -BeTrue
                    $prerequisite.Pending.Plan.ActiveEntries.Count | Should -Be 0
                }
                else {
                    $prerequisite.Pending | Should -BeNullOrEmpty
                }

                $eligibleReads = if ($ActiveCount -gt 0) { 0 } else { 1 }
                @($script:Calls | Where-Object { $_.Url -match 'roleEligibilityScheduleInstances' }).Count |
                    Should -Be $eligibleReads
            }

            It 'activates Tenant Governance Administrator in the role resolution and the termination role only on completion, with exactly one further sign-in whose token carries both' {
                $flow = New-RoleFlow -Kind Member -Held @() -SecondTokenRoles @('TGA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA', 'RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(403, 200)

                Invoke-RoleFlow -Session $flow.Session
                Set-NextToken -Flow $flow -Role @('TGA', 'RA')
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                # Vor der ersten richtig getippten Bestätigung ist nur die Rolle des Members aktiviert.
                $prerequisite.Ready | Should -BeTrue
                $prerequisite.Pending.Action | Should -Be 'Activate'
                Get-RolePost | Should -Be @($script:TgaId)
                $flow.Engine.Msal.Calls.Count | Should -Be 1

                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $session = $flow.Session
                $completion.Ready | Should -BeTrue
                $completion.Fatal | Should -BeFalse
                Get-RolePost | Should -Be @($script:TgaId, $script:RaId)
                $flow.Engine.Msal.Calls.Count | Should -Be 2
                $session.SignInCount | Should -Be 3
                $session.RoleName | Should -Be $script:TgaName
                $session.RoleActivated | Should -BeTrue
                $session.TerminationRoleName | Should -Be $script:RaName
                $session.TerminationRoleDefinitionId | Should -Be $script:RaId
                $session.TerminationRoleActivated | Should -BeTrue
                $session.TerminationRoleDelegated | Should -BeFalse
                $session.TerminationRoleReady | Should -BeTrue
                $session.TerminationRoleEndUtc | Should -Not -BeNullOrEmpty
                $session.Claims.Wids | Should -Contain $script:TgaId
                $session.Claims.Wids | Should -Contain $script:RaId
                Get-RoleUsedText -Session $session | Should -Be "$script:TgaName; Beenden: $script:RaName"
                @($script:Logged | Where-Object { $_.Message -like "Das gehaltene Token für 'member.example.com' enthält die Rolle '$script:RaName' nicht (Claim wids). Zweite Anmeldung:*" }).Count | Should -Be 1
                @($script:Logged | Where-Object { $_.Message -eq "Das neue Token für 'member.example.com' enthält auch die Rolle zum Beenden '$script:RaName' (Claim wids)." }).Count | Should -Be 1
                # Ein Lesezugriff mit HTTP 403 und einer nach der zweiten Anmeldung; die Rolle zum Beenden liest die Governance-API nicht.
                @(Get-GovernanceCall).Count | Should -Be 2
            }

            It 'activates only the termination role when Tenant Governance Administrator is already active and in the token' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA', 'RA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session
                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $completion.Ready | Should -BeTrue
                Get-RolePost | Should -Be @($script:RaId)
                $flow.Engine.Msal.Calls.Count | Should -Be 1
                $flow.Session.RoleActivated | Should -BeFalse
                $flow.Session.TerminationRoleActivated | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeTrue
                # Ein Lesezugriff in der Rollenauflösung; nach der zweiten Anmeldung für die Rolle zum Beenden folgt keiner.
                @(Get-GovernanceCall).Count | Should -Be 1
            }

            It 'keeps the held token and drops only the termination when the second sign-in, needed for the termination role alone, fails' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -NoSecondToken -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session
                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $session = $flow.Session
                $completion.Ready | Should -BeFalse
                $completion.Fatal | Should -BeFalse
                $completion.Missing | Should -BeLike "zweite Anmeldung für die Rolle zum Beenden '$script:RaName' fehlgeschlagen; das gehaltene Token bleibt in Gebrauch (Die zweite Anmeldung am Tenant 'member.example.com'*"
                $session.TerminationRoleProblem | Should -BeExactly $completion.Missing
                $session.RoleReady | Should -BeTrue
                $session.RoleName | Should -Be $script:TgaName
                $session.TerminationRoleReady | Should -BeFalse
                $session.TerminationRoleName | Should -Be ''
                $session.TerminationRoleActivated | Should -BeTrue
                # Das gehaltene Token bleibt unverändert und trägt die Rolle des Members; die Engine bekam kein neues.
                $session.Claims.Wids | Should -Contain $script:TgaId
                $session.Claims.Wids | Should -Not -Contain $script:RaId
                $flow.Engine.Stored.Count | Should -Be 0
                Get-RolePost | Should -Be @($script:RaId)
                Test-RoleActivatedInRun -Session $session | Should -BeTrue
                Get-RoleUsedText -Session $session | Should -Be $script:TgaName
            }

            It 'still stops the Member when the second sign-in for the Member role fails, before anything is activated for terminating' {
                $flow = New-RoleFlow -Kind Member -Held @() -NoSecondToken -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('TGA', 'RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(403, 200)

                { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage "*Die zweite Anmeldung am Tenant 'member.example.com'*nicht abgeschlossen*"

                $flow.Session.RoleReady | Should -BeFalse
                $flow.Session.TerminationRoleReady | Should -BeFalse
                Test-RoleActivatedInRun -Session $flow.Session | Should -BeTrue
                Get-RolePost | Should -Be @($script:TgaId)
            }

            It 'needs no activation and no second sign-in when both roles are active and in the token' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA', 'RA')) -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -BeTrue
                $prerequisite.Pending | Should -BeNullOrEmpty
                Get-RolePost | Should -BeNullOrEmpty
                $flow.Engine.Msal.Calls.Count | Should -Be 0
                $flow.Session.SignInCount | Should -Be 1
                $flow.Session.TerminationRoleName | Should -Be $script:RaName
                $flow.Session.TerminationRoleActivated | Should -BeFalse
                $flow.Session.TerminationRoleReady | Should -BeTrue
                @($script:Logged | Where-Object { $_.Message -like "Rolle zum Beenden '$script:RaName' ist in 'member.example.com' bereits aktiv, Restlaufzeit * Minuten; das Token enthält sie (Claim wids)." }).Count | Should -Be 1
            }

            It 'signs in a second time, once and only on completion, when the termination role is active but missing in the held token' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA', 'RA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA', 'RA')) -GovernanceStatus @(200, 200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Pending.Action | Should -Be 'SignIn'
                $flow.Engine.Msal.Calls.Count | Should -Be 0

                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $completion.Ready | Should -BeTrue
                Get-RolePost | Should -BeNullOrEmpty
                $flow.Engine.Msal.Calls.Count | Should -Be 1
                $flow.Session.TerminationRoleReady | Should -BeTrue
                $flow.Session.TerminationRoleActivated | Should -BeFalse
                @($script:Logged | Where-Object { $_.Message -like "Das gehaltene Token für 'member.example.com' enthält die Rolle '$script:RaName' nicht (Claim wids). Zweite Anmeldung:*" }).Count | Should -Be 1
            }

            It 'uses Global Administrator for terminating with a WARNING when Relationship Administrator is neither active nor eligible' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'GA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA', 'GA')) -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -BeTrue
                $flow.Session.TerminationRoleName | Should -Be $script:GaName
                $flow.Session.TerminationRoleReady | Should -BeTrue
                Get-RolePost | Should -BeNullOrEmpty
                $warnings = @(Get-LoggedWarning)
                $warnings.Count | Should -Be 1
                $warnings[0] | Should -BeLike "Rückfall auf 'Global Administrator' zum Beenden in 'member.example.com': 'Tenant Governance Relationship Administrator' ist weder aktiv noch in PIM berechtigt*"
            }

            It 'prefers an eligible Relationship Administrator over an active Global Administrator, in the fixed order' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'GA') -SecondTokenRoles @('TGA', 'GA', 'RA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA', 'GA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session
                Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending | Out-Null

                $flow.Session.TerminationRoleName | Should -Be $script:RaName
                Get-RolePost | Should -Be @($script:RaId)
                @(Get-LoggedWarning).Count | Should -Be 0
            }

            It 'activates Global Administrator only once when it serves as the session role and as the termination role, with one WARNING for the role and tenant' {
                $flow = New-RoleFlow -Kind Member -Held @() -SecondTokenRoles @('GA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Eligible @(New-TestRoleInstances -Role @('GA')) -TenantDefaultMinutes 480 -GovernanceStatus @(403, 200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -BeTrue
                $prerequisite.Pending | Should -BeNullOrEmpty
                Get-RolePost | Should -Be @($script:GaId)
                $flow.Engine.Msal.Calls.Count | Should -Be 1
                $flow.Session.RoleName | Should -Be $script:GaName
                $flow.Session.TerminationRoleName | Should -Be $script:GaName
                $flow.Session.TerminationRoleReady | Should -BeTrue
                $flow.Session.TerminationRoleActivated | Should -BeTrue
                @($script:Logged | Where-Object { $_.Message -eq "Die Rolle 'Global Administrator' dient in 'member.example.com' auch zum Beenden von Beziehungen." }).Count | Should -Be 1
                # Eine Warnung je Rolle und Tenant: Der Rückfall für die Rolle des Members gilt auch für das Beenden.
                $warnings = @(Get-LoggedWarning)
                $warnings.Count | Should -Be 1
                $warnings[0] | Should -BeLike "Rückfall auf 'Global Administrator' in 'member.example.com': 'Tenant Governance Administrator' ist weder aktiv noch in PIM berechtigt*"
            }

            It 'reports the missing termination role when neither termination role exists, and prepares the Member role as usual' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $expected = "aktive oder in PIM aktivierbare Rolle 'Tenant Governance Relationship Administrator' (ersatzweise 'Global Administrator'; 'Tenant Governance Administrator' genügt nicht)"
                $prerequisite.Ready | Should -BeFalse
                @($prerequisite.Missing).Count | Should -Be 1
                @($prerequisite.Missing)[0] | Should -BeExactly $expected
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeFalse
                $flow.Session.TerminationRoleProblem | Should -BeExactly $expected
                # Die Prüfung selbst warnt nicht: Die Phase BEENDEN gibt genau eine gesammelte Meldung mit Tenant und Konto aus.
                @(Get-LoggedWarning).Count | Should -Be 0
                Get-RolePost | Should -BeNullOrEmpty
                $flow.Engine.Msal.Calls.Count | Should -Be 0
            }

            It 'does not renew an expiring termination role without -RenewExpiringRole: it is reported as missing, with the hint to deactivate it in the portal' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -ExtraScopes $script:TerminationScope
                $expiring = New-ExpiringRole -Role RA -EndMinutes 4
                Set-RoleScenario -Active (@(New-TestRoleInstances -Role @('TGA')) + @($expiring)) -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session

                $prerequisite.Ready | Should -BeFalse
                @($prerequisite.Missing)[0] | Should -BeLike "aktive Rolle 'Tenant Governance Relationship Administrator' mit mindestens 15 Minuten Restlaufzeit (aktuell * Minuten). Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole; bitte die Rolle im Entra Admin Center deaktivieren*"
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeFalse
                Get-RolePost | Should -BeNullOrEmpty
            }

            It 'renews an expiring termination role with -RenewExpiringRole only on completion: selfDeactivate, selfActivate and one second sign-in' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA', 'RA') -SecondTokenRoles @('TGA', 'RA') -ExtraScopes $script:TerminationScope
                $expiring = New-ExpiringRole -Role RA -EndMinutes 4
                Set-RoleScenario -Active (@(New-TestRoleInstances -Role @('TGA')) + @($expiring)) -TenantDefaultMinutes 480 -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session -Renew

                $prerequisite.Ready | Should -BeTrue
                $prerequisite.Pending.Action | Should -Be 'Renew'
                Get-RolePost | Should -BeNullOrEmpty

                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $completion.Ready | Should -BeTrue
                $posted = @(Get-PostedBody)
                $posted.action | Should -Be @('selfDeactivate', 'selfActivate')
                $posted.roleDefinitionId | Should -Be @($script:RaId, $script:RaId)
                $flow.Engine.Msal.Calls.Count | Should -Be 1
                $flow.Session.TerminationRoleActivated | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeTrue
                @($script:Logged | Where-Object { $_.Message -like "Rolle erneuert: Restlaufzeit vorher * Minuten, aktiviert für * Minuten (Rolle zum Beenden '$script:RaName' in member.example.com)" }).Count | Should -Be 1
            }

            It 'drops only the termination when the activation of the termination role fails' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -ActivationError 'The following policy rules failed: ["MfaRule"]' -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session
                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $completion.Ready | Should -BeFalse
                $completion.Fatal | Should -BeFalse
                $completion.Missing | Should -BeLike "Rolle 'Tenant Governance Relationship Administrator' konnte über PIM nicht aktiviert werden (Die PIM-Aktivierung der Rolle 'Tenant Governance Relationship Administrator' verlangt MFA*)"
                $flow.Session.TerminationRoleProblem | Should -BeExactly $completion.Missing
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeFalse
                $flow.Engine.Msal.Calls.Count | Should -Be 0
            }

            It 'drops only the termination when the role is missing in the new token after the second sign-in' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -SecondTokenRoles @('TGA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(200)

                Invoke-RoleFlow -Session $flow.Session
                $prerequisite = Invoke-TerminationPrerequisite -Session $flow.Session
                $completion = Invoke-TerminationCompletion -Session $flow.Session -Pending $prerequisite.Pending

                $completion.Ready | Should -BeFalse
                $completion.Missing | Should -BeExactly "Rolle 'Tenant Governance Relationship Administrator' fehlt auch nach der zweiten Anmeldung im Claim wids des Tokens"
                $flow.Session.RoleReady | Should -BeTrue
                $flow.Session.TerminationRoleReady | Should -BeFalse
                @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "Die Rolle zum Beenden 'Tenant Governance Relationship Administrator' fehlt auch nach der zweiten Anmeldung*" }).Count | Should -Be 1
            }

            It 'does not resolve or activate the termination role under -WhatIf: the BEENDEN phase only lists the question' {
                $flow = New-RoleFlow -Kind Member -Held @('TGA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -TenantDefaultMinutes 480 -GovernanceStatus @(200)
                Invoke-RoleFlow -Session $flow.Session -WhatIf
                $script:Calls.Clear()
                $script:PhaseMember = $flow.Session
                $script:PhaseMaster = (New-RoleFlow -Kind Master -Held @('TGA')).Session
                $script:PhasePlan = [pscustomobject]@{ Templates = @(); KnownTemplates = @(); TemplatesLoaded = $true }
                Mock Get-TerminationPromptMode { 'WhatIf' }
                Mock Get-GovernanceRelationship { New-RawRelationship -Id 'rel-orphan-whatif' -PolicyId 'deleted-template' }
                Mock Read-TerminationAnswer { throw 'Unter -WhatIf wird nichts gefragt.' }

                $result = Use-GovernanceSession -Session $flow.Session -ScriptBlock {
                    Invoke-TerminationPhase -MemberSession $script:PhaseMember -MasterSession $script:PhaseMaster -Plan $script:PhasePlan -TimeoutSeconds 5
                }

                $result.Terminated | Should -Be 0
                $result.Skipped | Should -Be 0
                $script:Calls.Count | Should -Be 0
                $flow.Engine.Msal.Calls.Count | Should -Be 0
                $flow.Session.TerminationRoleReady | Should -BeFalse
                Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
                @($script:Logged | Where-Object { $_.Message -eq 'WhatIf: member.example.com: 1 Frage(n) zum Beenden aufgelistet; es wird nichts gefragt, nichts gesendet und nichts beendet.' }).Count | Should -Be 1
            }

            It 'refuses the Master session: a relationship is never terminated there, and nothing is read or activated' {
                $flow = New-RoleFlow -Kind Master -Held @('TGA') -ExtraScopes $script:TerminationScope
                Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -Eligible @(New-TestRoleInstances -Role @('RA')) -GovernanceStatus @(200)
                Invoke-RoleFlow -Session $flow.Session
                $script:Calls.Clear()
                $pending = [pscustomobject]@{ Action = 'SignIn'; Plan = $null; PrincipalId = ''; Lifetime = $null }

                { Invoke-TerminationPrerequisite -Session $flow.Session } | Should -Throw -ExpectedMessage '*Resolve-TerminationPrerequisite gehört in die Member-Sitzung*'
                { Invoke-TerminationCompletion -Session $flow.Session -Pending $pending } | Should -Throw -ExpectedMessage '*Complete-TerminationRole gehört in die Member-Sitzung*'

                $flow.Session.TerminationRoleName | Should -Be ''
                $flow.Session.TerminationRoleReady | Should -BeFalse
                $script:Calls.Count | Should -Be 0
                $flow.Engine.Msal.Calls.Count | Should -Be 0
            }
        }
    }

    Context 'failures before the role can be used' {
        It 'stops with the 403 hint when the role is active and in the token but the governance API still denies' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(403)

            $caught = $null

            try { Invoke-RoleFlow -Session $flow.Session } catch { $caught = $_ }

            $caught.Exception.Data['GovernanceFriendlyMessage'] |
                Should -BeLike "*mit der Rolle 'Tenant Governance Administrator' fehlgeschlagen*HTTP 403*"
            $caught.Exception.Data['GraphStatusCode'] | Should -Be 403

            $flow.Session.RoleReady | Should -BeFalse
        }

        It 'stops with the HTTP error when the governance read fails for another reason' {
            $flow = New-RoleFlow -Kind Master -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(500)

            $caught = $null

            try { Invoke-RoleFlow -Session $flow.Session } catch { $caught = $_ }

            $caught.Exception.Data['GovernanceFriendlyMessage'] |
                Should -BeLike '*Governance-Lesezugriff (GeneralGovernanceRead)*fehlgeschlagen*'
            $caught.Exception.Data['GraphStatusCode'] | Should -Be 500
        }

        It 'fails the tenant with a clear message and no retry loop when the circuit breaker is open' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA')) -GovernanceStatus @(0)

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*Schutzschalter*kein erneuter Versuch*'

            @(Get-GovernanceCall).Count | Should -Be 1
            $script:Sleeps.Count | Should -Be 0
        }

        It 'reports a failure of the PIM check with the tenant' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Mock Get-GovernanceRoleInstance { throw (New-TestGraphError -StatusCode 403) }

            { Invoke-RoleFlow -Session $flow.Session } | Should -Throw -ExpectedMessage '*403*'
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter {
                $Level -eq 'ERROR' -and $Message -like "*PIM-Rollen in 'member.example.com'*fehlgeschlagen*HTTP 403*"
            }

            @(Get-GovernanceCall).Count | Should -Be 0
        }
    }

    Context 'session guard' {
        It 'refuses to run outside of the session of the tenant and sends nothing' {
            $flow = New-RoleFlow -Kind Member -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA'))

            { Initialize-GovernanceRole -Session $flow.Session } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'

            $script:Calls.Count | Should -Be 0
        }

        It 'refuses to run for a Member inside the session of the Master' {
            $member = New-RoleFlow -Kind Member -Held @('TGA')
            $master = New-RoleFlow -Kind Master -Held @('TGA')
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA'))
            $script:ForeignMember = $member.Session

            {
                Use-GovernanceSession -Session $master.Session -ScriptBlock { Initialize-GovernanceRole -Session $script:ForeignMember }
            } | Should -Throw -ExpectedMessage "*'member.example.com'*Use-GovernanceSession*"

            $script:Calls.Count | Should -Be 0
        }

        It 'requires a signed-in session and sends nothing' {
            $session = New-TestSession -Kind Member
            Set-RoleScenario -Active @(New-TestRoleInstances -Role @('TGA'))

            { Invoke-RoleFlow -Session $session } | Should -Throw -ExpectedMessage '*nicht angemeldet*Connect-GovernanceTenant*'

            $script:Calls.Count | Should -Be 0
        }
    }
}

Describe 'New-MemberResult' {
    It 'offers exactly the statuses Invited, Ready, Pending, Failed and Planned' {
        $validate = (Get-Command -Name New-MemberResult).Parameters['Status'].Attributes |
            Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] }

        $validate.ValidValues | Should -Be @('Invited', 'Ready', 'Pending', 'Failed', 'Planned')
    }

    It 'rejects the status FreshTokenRequired' {
        { New-MemberResult -Member 'm.example.com' -Status 'FreshTokenRequired' } | Should -Throw
    }

    It 'carries the role and shows only Member, Status, InvitationId and Duration by default' {
        $parameters = @{
            Member        = 'm.example.com'
            Status        = 'Invited'
            Mode          = 'onboarding'
            InvitationId  = 'i1'
            RoleUsed      = 'Global Administrator'
            RoleActivated = $true
            Duration      = [timespan]::FromSeconds(75)
        }

        $result = New-MemberResult @parameters

        $result.RoleUsed | Should -Be 'Global Administrator'
        $result.RoleActivated | Should -BeTrue
        $result.Duration | Should -Be '00:01:15'
        $result.DurationSeconds | Should -Be 75
        $result.PSObject.Properties.Name | Should -Not -Contain 'FreshTokenRequired'
        $result.PSObject.Properties.Name | Should -Be @(
            'Member', 'Status', 'Mode', 'InvitationId', 'InvitationReused', 'RoleUsed', 'RoleActivated', 'Duration', 'DurationSeconds', 'Message', 'Templates', 'TemplateCount',
            'Created', 'Renewed', 'Current', 'Pending', 'Orphans', 'Empty', 'Terminated', 'TerminationFailed', 'TerminationSkipped', 'TerminationDeclined'
        )
        $result.PSStandardMembers.DefaultDisplayPropertySet.ReferencedPropertyNames | Should -Be @('Member', 'Status', 'InvitationId', 'Duration')
    }

    It 'carries the counts of Phase 2 and has them at 0 when Phase 2 did not run' {
        $without = New-MemberResult -Member 'm.example.com' -Status 'Invited'
        $with = New-MemberResult -Member 'm.example.com' -Status 'Ready' -Created 2 -Renewed 1 -Current 3 -Pending 4 -Orphans 5 -Empty 6 -Terminated 7 -TerminationFailed 8 -TerminationSkipped 9 -TerminationDeclined 10

        foreach ($name in 'Created', 'Renewed', 'Current', 'Pending', 'Orphans', 'Empty', 'Terminated', 'TerminationFailed', 'TerminationSkipped', 'TerminationDeclined') {
            $without.$name | Should -Be 0
        }

        @($with.Created, $with.Renewed, $with.Current, $with.Pending, $with.Orphans, $with.Empty, $with.Terminated, $with.TerminationFailed, $with.TerminationSkipped, $with.TerminationDeclined) | Should -Be @(2, 1, 3, 4, 5, 6, 7, 8, 9, 10)
    }

    It 'carries the discovered templates and their count, and no template by default' {
        $templates = @(
            [pscustomobject]@{ DisplayName = 'Bnk-Tier0-01' }
            [pscustomobject]@{ DisplayName = 'Bnk-Tier1-01' }
        )

        $withTemplates = New-MemberResult -Member 'm.example.com' -Status 'Invited' -Templates $templates
        $without = New-MemberResult -Member 'm.example.com' -Status 'Failed'

        $withTemplates.Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-01')
        $withTemplates.TemplateCount | Should -Be 2
        @($without.Templates).Count | Should -Be 0
        $without.TemplateCount | Should -Be 0
    }
}

Describe 'Get-MemberPlan' {
    BeforeEach {
        Mock Write-Log {}
        Mock Get-GovernanceRelationship { @() }
    }

    It 'fails the Member whose tenant ID could not be resolved' {
        $plan = Get-MemberPlan -MemberFqdn 'unknown.example.com' -MemberTenantId '' -MasterTenantId $script:MasterId

        $plan.Error | Should -Match 'konnte nicht ermittelt werden'
        Should -Invoke Get-GovernanceRelationship -Times 0 -Exactly
    }

    It 'rejects a Member that resolves to the Master tenant' {
        $plan = Get-MemberPlan -MemberFqdn 'same.example.com' -MemberTenantId $script:MasterId.ToUpperInvariant() -MasterTenantId $script:MasterId

        $plan.Error | Should -Match 'entspricht dem Master-Tenant'
        Should -Invoke Get-GovernanceRelationship -Times 0 -Exactly
    }

    It 'decides the mode by any active relationship: <Name>' -ForEach @(
        @{ Name = 'active managed relationship'; Status = 'active'; CreatedType = 'manual'; PolicyId = 'template-1'; Mode = 'reconciliation'; Managed = 1 }
        @{ Name = 'active addOnTenant relationship'; Status = 'active'; CreatedType = 'addOnTenant'; PolicyId = 'template-1'; Mode = 'reconciliation'; Managed = 0 }
        @{ Name = 'active relationship on the default template'; Status = 'active'; CreatedType = 'manual'; PolicyId = 'default'; Mode = 'reconciliation'; Managed = 0 }
        @{ Name = 'termination requested by the governing tenant'; Status = 'terminationRequestedByGoverningTenant'; CreatedType = 'manual'; PolicyId = 'template-1'; Mode = 'onboarding'; Managed = 0 }
    ) {
        $script:Relationship = [pscustomobject]@{
            governedTenantId  = $script:MemberId
            governingTenantId = $script:MasterId
            governingTenantName = 'Master GmbH'
            status            = $Status
            createdType       = $CreatedType
            policySnapshot    = [pscustomobject]@{ policyId = $PolicyId }
        }
        Mock Get-GovernanceRelationship { $script:Relationship }

        $plan = Get-MemberPlan -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId -MasterTenantId $script:MasterId

        $plan.Error | Should -BeNullOrEmpty
        $plan.Mode | Should -Be $Mode
        $plan.ManagedCount | Should -Be $Managed
    }

    It 'chooses onboarding without any relationship' {
        $plan = Get-MemberPlan -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId -MasterTenantId $script:MasterId

        $plan.Mode | Should -Be 'onboarding'
        $plan.ActiveCount | Should -Be 0
    }

    It 'starts without group, prefix and templates, which the template discovery fills in later' {
        $plan = Get-MemberPlan -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId -MasterTenantId $script:MasterId

        $plan.Group | Should -BeNullOrEmpty
        $plan.Prefix | Should -BeNullOrEmpty
        @($plan.Templates).Count | Should -Be 0
        @($plan.KnownTemplates).Count | Should -Be 0
    }

    It 'reports a read failure as an error of this Member only' {
        Mock Get-GovernanceRelationship { throw 'boom' }

        $plan = Get-MemberPlan -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId -MasterTenantId $script:MasterId

        $plan.Error | Should -Match 'Die Beziehungen konnten im Master nicht gelesen werden'
        $plan.Mode | Should -BeNullOrEmpty
    }
}

Describe 'Assert-SessionKind' {
    BeforeEach {
        $script:ActiveSession = $null
    }

    It 'accepts the session of the expected kind' {
        $master = New-TestSession -Kind Master

        { Use-GovernanceSession -Session $master -ScriptBlock { Assert-SessionKind -Kind Master -Operation 'Test' } } | Should -Not -Throw
    }

    It 'stops in the session of the other kind and names the operation, both kinds and the tenant' {
        $member = New-TestSession -Kind Member

        { Use-GovernanceSession -Session $member -ScriptBlock { Assert-SessionKind -Kind Master -Operation 'Confirm-X' } } |
            Should -Throw -ExpectedMessage "*Confirm-X gehört in die Master-Sitzung*die Member-Sitzung für den Tenant 'member.example.com'*nicht gesendet*"
    }

    It 'stops without any session' {
        { Assert-SessionKind -Kind Member -Operation 'New-X' } |
            Should -Throw -ExpectedMessage '*New-X*ohne aktive Governance-Sitzung*Use-GovernanceSession mit der Member-Sitzung*'
    }
}

Describe 'Select-GovernanceRelationshipByStatus' {
    BeforeAll {
        $script:RelationshipStatuses = @(
            [pscustomobject]@{ id = 'active'; status = 'active'; Member = 'member-a.example.com' }
            [pscustomobject]@{ id = 'terminated'; status = 'terminated'; Member = 'member-c.example.com' }
            [pscustomobject]@{ id = 'unknown'; status = 'futureStatus'; Member = 'member-d.example.com' }
        )
    }

    It 'maps <Filter> to only the actual supported relationship status values' -ForEach @(
        @{ Filter = 'Active'; Expected = @('active') }
        @{ Filter = 'Terminated'; Expected = @('terminated') }
        @{ Filter = 'All'; Expected = @('active', 'terminated', 'futureStatus') }
    ) {
        $selected = @(
            Select-GovernanceRelationshipByStatus -Relationship $script:RelationshipStatuses -RelationshipStatus $Filter
        )

        @($selected | ForEach-Object { $_.status }) | Should -Be $Expected
    }

    It 'returns the original objects without adding or normalizing properties' {
        $selected = @(
            Select-GovernanceRelationshipByStatus -Relationship $script:RelationshipStatuses -RelationshipStatus 'Active'
        )

        $selected.Count | Should -Be 1
        [object]::ReferenceEquals($selected[0], $script:RelationshipStatuses[0]) | Should -BeTrue
        @($selected[0].PSObject.Properties.Name | Where-Object { $_ -ceq 'Status' }).Count | Should -Be 0
        @($selected[0].PSObject.Properties.Name) | Should -Be @('id', 'status', 'Member')
    }
}

Describe 'Get-MemberPreflightError' {
    It 'reports a tenant ID that could not be resolved' {
        Get-MemberPreflightError -MemberFqdn 'm.example.com' -MemberTenantId '' -MasterTenantId $script:MasterId |
            Should -Match "Tenant-ID zu 'm\.example\.com' konnte nicht ermittelt werden"
    }

    It 'reports the Master tenant without regard to case' {
        Get-MemberPreflightError -MemberFqdn 'm.example.com' -MemberTenantId $script:MasterId.ToUpperInvariant() -MasterTenantId $script:MasterId |
            Should -Match 'entspricht dem Master-Tenant'
    }

    It 'returns nothing for a Member that can be processed' {
        Get-MemberPreflightError -MemberFqdn 'm.example.com' -MemberTenantId $script:MemberId -MasterTenantId $script:MasterId |
            Should -BeNullOrEmpty
    }
}

Describe 'Phase 1 Graph functions' {
    BeforeAll {
        function Invoke-Phase1Call {
            param([string] $Name)

            switch ($Name) {
                'Get-GovernanceRelationship' { Get-GovernanceRelationship -GovernedTenantId $script:MemberId -GoverningTenantId $script:MasterId }
                'Assert-InvitationsEnabled' { Assert-InvitationsEnabled }
                'Get-GovernanceInvitation' { Get-GovernanceInvitation -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId }
                'New-GovernanceInvitation' { New-GovernanceInvitation -GoverningTenantId $script:MasterId }
                'Confirm-GovernanceInvitation' { Confirm-GovernanceInvitation -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 0 }
            }
        }

        function New-RawInvitation {
            param(
                [string] $Id,
                [string] $Governing = $script:MasterId,
                [string] $Governed = $script:MemberId,
                [double] $Days = 3
            )

            return [pscustomobject]@{
                id                 = $Id
                governingTenantId  = $Governing
                governedTenantId   = $Governed
                createdDateTime    = [datetime]::UtcNow.AddDays(-1).ToString('o')
                expirationDateTime = [datetime]::UtcNow.AddDays($Days).ToString('o')
            }
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        Mock Write-Log {}
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        Mock Invoke-AzureApiRequest {}
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    Context 'session guards' {
        It '<_> stops outside of Use-GovernanceSession and sends nothing' -ForEach @(
            'Get-GovernanceRelationship'
            'Assert-InvitationsEnabled'
            'Get-GovernanceInvitation'
            'New-GovernanceInvitation'
            'Confirm-GovernanceInvitation'
        ) {
            $script:CallName = $_

            { Invoke-Phase1Call -Name $script:CallName } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It '<_> stops in the session of a Member, because it belongs to the Master' -ForEach @(
            'Get-GovernanceRelationship'
            'Assert-InvitationsEnabled'
            'Confirm-GovernanceInvitation'
        ) {
            $script:CallName = $_

            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Invoke-Phase1Call -Name $script:CallName } } |
                Should -Throw -ExpectedMessage '*gehört in die Master-Sitzung*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It 'New-GovernanceInvitation stops in the session of the Master, because it belongs to the Member' {
            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { New-GovernanceInvitation -GoverningTenantId $script:MasterId } } |
                Should -Throw -ExpectedMessage '*gehört in die Member-Sitzung*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }
    }

    Context 'Get-GovernanceRelationship' {
        It 'filters on the governed tenant on the server and on both tenants on the client' {
            $script:Items = @(
                [pscustomobject]@{ id = 'r1'; governedTenantId = $script:MemberId; governingTenantId = $script:MasterId }
                [pscustomobject]@{ id = 'r2'; governedTenantId = $script:MemberId; governingTenantId = '00000000-0000-0000-0000-0000000000c3' }
                [pscustomobject]@{ id = 'r3'; governedTenantId = '00000000-0000-0000-0000-0000000000c3'; governingTenantId = $script:MasterId }
            )
            Mock Get-GraphCollection { $script:RequestedUri = $Uri; $script:Items }

            $found = @(Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-GovernanceRelationship -GovernedTenantId $script:MemberId -GoverningTenantId $script:MasterId
                })

            $found.id | Should -Be @('r1')
            [uri]::UnescapeDataString($script:RequestedUri) |
                Should -Be ('{0}?$filter=governedTenantId eq ''{1}''' -f $script:RelationshipsEndpoint, $script:MemberId)
        }

        It 'rejects a tenant ID that is no GUID before reading' {
            Mock Get-GraphCollection {}

            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { Get-GovernanceRelationship -GovernedTenantId "x' or 1 eq 1" }
            } | Should -Throw -ExpectedMessage '*Ungültige Tenant-ID*'

            Should -Invoke Get-GraphCollection -Times 0 -Exactly
        }

        It 'keeps the existing paged Graph collection for all relationships and filters only afterward' {
            $next = $script:RelationshipsEndpoint + '?$skiptoken=2'
            Mock Invoke-Graph {
                if ($Uri -eq $script:RelationshipsEndpoint) {
                    return [pscustomobject]@{
                        value             = @([pscustomobject]@{
                                id                 = 'rel-active'
                                governingTenantId  = $script:MasterId
                                governedTenantId   = $script:MemberId
                                status             = 'active'
                            })
                        '@odata.nextLink' = $next
                    }
                }

                [pscustomobject]@{
                    value = @([pscustomobject]@{
                            id                 = 'rel-terminated'
                            governingTenantId  = $script:MasterId
                            governedTenantId   = $script:MemberId
                            status             = 'terminated'
                        })
                }
            }

            $all = @(Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-AllGovernanceRelationship -GoverningTenantId $script:MasterId
                })
            $active = @(Select-GovernanceRelationshipByStatus -Relationship $all -RelationshipStatus 'Active')

            $all.id | Should -Be @('rel-active', 'rel-terminated')
            $active.id | Should -Be @('rel-active')
            Should -Invoke Invoke-Graph -Times 2 -Exactly
        }
    }

    Context 'Assert-InvitationsEnabled' {
        It 'accepts enabled invitations after one read of the settings' {
            Mock Invoke-Graph { [pscustomobject]@{ canReceiveInvitations = $true } }

            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { Assert-InvitationsEnabled } } | Should -Not -Throw

            Should -Invoke Invoke-Graph -Times 1 -Exactly -ParameterFilter { $Method -eq 'GET' -and $Uri -eq $script:SettingsEndpoint }
        }

        It 'stops when invitations are disabled or the setting is missing: <_>' -ForEach @('false', 'missing') {
            $script:Setting = if ($_ -eq 'false') { [pscustomobject]@{ canReceiveInvitations = $false } } else { [pscustomobject]@{} }
            Mock Invoke-Graph { $script:Setting }

            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { Assert-InvitationsEnabled } } |
                Should -Throw -ExpectedMessage '*Einladungen deaktiviert (canReceiveInvitations = false)*TenantGovernance-Setting.ReadWrite.All*'
        }

        It 'reports a read failure with the 403 hint' {
            Mock Invoke-Graph { throw (New-TestGraphError -StatusCode 403) }

            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { Assert-InvitationsEnabled } } |
                Should -Throw -ExpectedMessage '*Einstellung für Einladungen konnte im Master nicht gelesen werden*HTTP 403*'
        }
    }

    Context 'Get-GovernanceInvitation' {
        It 'lists the invitations of the Member to the Master, the latest expiry first' {
            Mock Get-GraphCollection {
                $script:RequestedUri = $Uri
                @(
                    New-RawInvitation -Id 'short' -Days 3
                    New-RawInvitation -Id 'long' -Days 6
                    New-RawInvitation -Id 'other-master' -Governing '00000000-0000-0000-0000-0000000000c3'
                    New-RawInvitation -Id 'other-member' -Governed '00000000-0000-0000-0000-0000000000c3'
                )
            }

            $found = @(Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Get-GovernanceInvitation -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId
                })

            $found.Id | Should -Be @('long', 'short')
            [uri]::UnescapeDataString($script:RequestedUri) |
                Should -Be ('{0}?$filter=governedTenantId eq ''{1}''' -f $script:InvitationsEndpoint, $script:MemberId)
        }

        It 'drops expired invitations with -ValidOnly' {
            Mock Get-GraphCollection { @((New-RawInvitation -Id 'expired' -Days -1), (New-RawInvitation -Id 'valid' -Days 2)) }

            $valid = @(Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Get-GovernanceInvitation -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId -ValidOnly
                })
            $all = @(Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Get-GovernanceInvitation -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId
                })

            $valid.Id | Should -Be @('valid')
            $all.Count | Should -Be 2
        }

        It 'returns nothing when there is no invitation' {
            Mock Get-GraphCollection { @() }

            @(Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Get-GovernanceInvitation -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId -ValidOnly
                }).Count | Should -Be 0
        }

        It 'rejects a tenant ID that is no GUID' {
            Mock Get-GraphCollection {}

            {
                Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Get-GovernanceInvitation -GoverningTenantId 'x' -GovernedTenantId $script:MemberId }
            } | Should -Throw -ExpectedMessage '*Ungültige Tenant-ID*'
        }
    }

    Context 'New-GovernanceInvitation' {
        It 'posts the governing tenant to the invitations endpoint of the Member and returns the invitation' {
            Mock Invoke-Graph {
                $script:Sent = [pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body }
                New-RawInvitation -Id 'new-1'
            }

            $invitation = Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                New-GovernanceInvitation -GoverningTenantId $script:MasterId
            }

            $invitation.Id | Should -Be 'new-1'
            $script:Sent.Method | Should -Be 'POST'
            $script:Sent.Uri | Should -Be $script:InvitationsEndpoint
            $script:Sent.Body.governingTenantId | Should -Be $script:MasterId
        }

        It 'fails when the answer has no ID' {
            Mock Invoke-Graph { [pscustomobject]@{} }

            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { New-GovernanceInvitation -GoverningTenantId $script:MasterId } } |
                Should -Throw -ExpectedMessage '*enthält keine ID*'
        }

        It 'rejects a governing tenant ID that is no GUID before sending' {
            Mock Invoke-Graph {}

            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { New-GovernanceInvitation -GoverningTenantId 'master.example.com' } } |
                Should -Throw -ExpectedMessage '*Ungültige Tenant-ID*'

            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }
    }

    Context 'Confirm-GovernanceInvitation' {
        BeforeEach {
            $script:Reads = 0
        }

        It 'returns the reported invitation at once and passes both tenants on' {
            Mock Get-GovernanceInvitation { $script:Reads++; ConvertTo-InvitationObject -Item (New-RawInvitation -Id 'i1') }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-GovernanceInvitation -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -ExpectedInvitationId 'i1' -TimeoutSeconds 60
            }

            $result.Id | Should -Be 'i1'
            $script:Sleeps.Count | Should -Be 0
            Should -Invoke Get-GovernanceInvitation -Times 1 -Exactly -ParameterFilter {
                $GoverningTenantId -eq $script:MasterId -and $GovernedTenantId -eq $script:MemberId -and $ValidOnly
            }
        }

        It 'waits with the backoff 2, 4, 8, 16, 30 until the invitation is visible' {
            Mock Get-GovernanceInvitation {
                $script:Reads++

                if ($script:Reads -gt 5) {
                    ConvertTo-InvitationObject -Item (New-RawInvitation -Id 'i1')
                }
            }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-GovernanceInvitation -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -ExpectedInvitationId 'i1' -TimeoutSeconds 600
            }

            $result.Id | Should -Be 'i1'
            $script:Sleeps | Should -Be @(2, 4, 8, 16, 30)
        }

        It 'uses another valid invitation of the Member and warns when the reported one is not visible' {
            Mock Get-GovernanceInvitation { ConvertTo-InvitationObject -Item (New-RawInvitation -Id 'other-1') }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-GovernanceInvitation -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -ExpectedInvitationId 'i1' -TimeoutSeconds 60
            }

            $result.Id | Should -Be 'other-1'
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq 'WARN' -and $Message -like '*i1*nicht sichtbar*other-1*' }
        }

        It 'returns nothing when no invitation becomes visible within the timeout' {
            Mock Get-GovernanceInvitation {}

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-GovernanceInvitation -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -ExpectedInvitationId 'i1' -TimeoutSeconds 0
            }

            $result | Should -BeNullOrEmpty
        }
    }
}

Describe 'Tenant group resolution' {
    BeforeAll {
        $script:GroupConfiguration = [pscustomobject]@{
            tenantGroupBank     = @(
                [pscustomobject]@{ tenantPrimaryDomain = 'bank1.example.com'; tenantId = '' }
                [pscustomobject]@{ tenantPrimaryDomain = 'bank2.example.com'; tenantId = '00000000-0000-0000-0000-0000000000B2' }
            )
            tenantGroupInhouse  = @([pscustomobject]@{ tenantPrimaryDomain = 'inhouse1.example.com'; tenantId = '' })
            tenantGroupResource = @([pscustomobject]@{ tenantPrimaryDomain = 'resource1.example.com'; tenantId = '' })
        }
        $script:TenantGroups = @(Get-TenantGroupList -Configuration $script:GroupConfiguration)
    }

    It 'maps tenantGroupBank to Bnk, tenantGroupInhouse to Atr and tenantGroupResource to Rss' {
        @($script:TenantGroupPrefixes.Keys) | Should -Be @('tenantGroupBank', 'tenantGroupInhouse', 'tenantGroupResource')
        @($script:TenantGroupPrefixes.Values) | Should -Be @('Bnk', 'Atr', 'Rss')
        @($script:TenantGroups.Prefix) | Should -Be @('Bnk', 'Atr', 'Rss')
    }

    It 'resolves the prefix of a tenant that is in exactly one group: <Fqdn>' -ForEach @(
        @{ Fqdn = 'bank1.example.com'; Group = 'tenantGroupBank'; Prefix = 'Bnk' }
        @{ Fqdn = 'inhouse1.example.com'; Group = 'tenantGroupInhouse'; Prefix = 'Atr' }
        @{ Fqdn = 'resource1.example.com'; Group = 'tenantGroupResource'; Prefix = 'Rss' }
    ) {
        $result = Resolve-MemberTenantGroup -MemberFqdn $Fqdn -TenantGroup $script:TenantGroups

        $result.Group | Should -Be $Group
        $result.Prefix | Should -BeExactly $Prefix
        $result.Error | Should -BeNullOrEmpty
    }

    It 'matches the domain without regard to case' {
        $result = Resolve-MemberTenantGroup -MemberFqdn 'RESOURCE1.Example.COM' -TenantGroup $script:TenantGroups

        $result.Group | Should -Be 'tenantGroupResource'
        $result.Prefix | Should -BeExactly 'Rss'
    }

    It 'matches by tenant ID when the entry carries one, whatever the domain and the case of the ID' {
        $parameters = @{
            MemberFqdn     = 'renamed.example.com'
            MemberTenantId = $script:MemberId
            TenantGroup    = $script:TenantGroups
        }

        $result = Resolve-MemberTenantGroup @parameters

        $result.Group | Should -Be 'tenantGroupBank'
        $result.Prefix | Should -BeExactly 'Bnk'
    }

    It 'never matches an entry without a tenant ID by a tenant ID' {
        $parameters = @{
            MemberFqdn     = 'unknown.example.com'
            MemberTenantId = '00000000-0000-0000-0000-0000000000c3'
            TenantGroup    = $script:TenantGroups
        }

        $result = Resolve-MemberTenantGroup @parameters

        $result.Prefix | Should -BeNullOrEmpty
        $result.Error | Should -Match 'steht in keiner Tenant-Gruppe'
    }

    It 'fails a tenant that is in none of the groups, names the groups and the file, and guesses none' {
        $parameters = @{
            MemberFqdn        = 'unknown.example.com'
            TenantGroup       = $script:TenantGroups
            ConfigurationPath = 'C:\cfg\governanceRelationships.json'
        }

        $result = Resolve-MemberTenantGroup @parameters

        $result.Group | Should -BeNullOrEmpty
        $result.Prefix | Should -BeNullOrEmpty
        $result.Error | Should -Match "'unknown\.example\.com' steht in keiner Tenant-Gruppe \(tenantGroupBank, tenantGroupInhouse, tenantGroupResource\)"
        $result.Error | Should -Match ([regex]::Escape("der Konfiguration 'C:\cfg\governanceRelationships.json'"))
        $result.Error | Should -Match 'nicht geraten'
    }

    It 'fails a tenant that is in two groups, names both and guesses none: <Case>' -ForEach @(
        @{ Case = 'by domain'; BankDomain = 'both.example.com'; BankId = ''; InhouseDomain = 'BOTH.example.com'; InhouseId = '' }
        @{ Case = 'by domain and by tenant ID'; BankDomain = 'both.example.com'; BankId = ''; InhouseDomain = 'other.example.com'; InhouseId = '00000000-0000-0000-0000-0000000000b2' }
    ) {
        $configuration = [pscustomobject]@{
            tenantGroupBank    = @([pscustomobject]@{ tenantPrimaryDomain = $BankDomain; tenantId = $BankId })
            tenantGroupInhouse = @([pscustomobject]@{ tenantPrimaryDomain = $InhouseDomain; tenantId = $InhouseId })
        }
        $parameters = @{
            MemberFqdn     = 'both.example.com'
            MemberTenantId = $script:MemberId
            TenantGroup    = @(Get-TenantGroupList -Configuration $configuration)
        }

        $result = Resolve-MemberTenantGroup @parameters

        $result.Group | Should -BeNullOrEmpty
        $result.Prefix | Should -BeNullOrEmpty
        $result.Error | Should -Match "'both\.example\.com' steht in mehreren Tenant-Gruppen \(tenantGroupBank, tenantGroupInhouse\)"
        $result.Error | Should -Match 'nicht geraten'
    }

    It 'counts several entries of the same group as one group' {
        $configuration = [pscustomobject]@{
            tenantGroupBank = @(
                [pscustomobject]@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = '' }
                [pscustomobject]@{ tenantPrimaryDomain = 'TWICE.example.com'; tenantId = '' }
            )
        }

        $result = Resolve-MemberTenantGroup -MemberFqdn 'twice.example.com' -TenantGroup @(Get-TenantGroupList -Configuration $configuration)

        $result.Prefix | Should -BeExactly 'Bnk'
        $result.Error | Should -BeNullOrEmpty
    }

    It 'reads the three groups, treats a missing group as empty and ignores other tenantGroup keys' {
        $configuration = [pscustomobject]@{
            tenantGroupBank  = @([pscustomobject]@{ tenantPrimaryDomain = ' bank1.example.com '; tenantId = '' })
            tenantGroupExtra = @([pscustomobject]@{ tenantPrimaryDomain = 'extra.example.com'; tenantId = '' })
        }

        $groups = @(Get-TenantGroupList -Configuration $configuration)

        $groups.Name | Should -Be @('tenantGroupBank', 'tenantGroupInhouse', 'tenantGroupResource')
        $groups[0].Entries[0].TenantPrimaryDomain | Should -Be 'bank1.example.com'
        @($groups[1].Entries).Count | Should -Be 0
        (Resolve-MemberTenantGroup -MemberFqdn 'extra.example.com' -TenantGroup $groups).Error | Should -Match 'steht in keiner Tenant-Gruppe'
    }
}

Describe 'Configuration file' {
    It 'accepts the file of this Master without regard to case' {
        $path = New-TestConfiguration -Master 'Master.Example.com' -Group @{ tenantGroupBank = @('bank1.example.com') }

        $configuration = Read-GovernanceConfiguration -ConfigurationPath $path -GoverningTenantFqdn 'master.example.com'

        @((Get-TenantGroupList -Configuration $configuration)[0].Entries).Count | Should -Be 1
    }

    It 'stops when governanceTenantPrimaryDomain belongs to another Master' {
        $path = New-TestConfiguration -Master 'other.example.com' -Group @{ tenantGroupBank = @('bank1.example.com') }

        { Read-GovernanceConfiguration -ConfigurationPath $path -GoverningTenantFqdn 'master.example.com' } |
            Should -Throw -ExpectedMessage "*gehört zum Master 'other.example.com', nicht zu 'master.example.com'*"
    }

    It 'lists the Members of all groups without duplicates and refuses another Master' {
        $groups = @{
            tenantGroupBank     = @('a.example.com', 'b.example.com')
            tenantGroupInhouse  = @('A.example.com')
            tenantGroupResource = @('c.example.com')
        }
        $path = New-TestConfiguration -Group $groups

        @(Get-GovernedTenantList -ConfigurationPath $path -GoverningTenantFqdn 'master.example.com') |
            Should -Be @('a.example.com', 'b.example.com', 'c.example.com')
        { Get-GovernedTenantList -ConfigurationPath $path -GoverningTenantFqdn 'other.example.com' } |
            Should -Throw -ExpectedMessage '*gehört zum Master*'
    }

    It 'selects the requested Members from the configuration and refuses one that is not in it' {
        $path = New-TestConfiguration -Group @{ tenantGroupBank = @('a.example.com', 'b.example.com') }
        $parameters = @{ ConfigurationPath = $path; GoverningTenantFqdn = 'master.example.com' }

        @(Get-GovernedTenantList @parameters -GovernedTenantFqdn 'B.example.com') | Should -Be @('B.example.com')
        { Get-GovernedTenantList @parameters -GovernedTenantFqdn 'x.example.com' } |
            Should -Throw -ExpectedMessage "*Der Member 'x.example.com' steht nicht in der Konfiguration*"
    }

    It 'builds ordered configured-Member metadata with names, FQDNs, groups and prefixes' {
        $path = New-TestConfiguration -Group @{
            tenantGroupBank = @(
                @{ Domain = 'bank.example.com'; Id = 'id-1'; Name = 'Member002' }
                @{ Domain = 'fallback.example.com'; Id = 'id-2' }
            )
            tenantGroupInhouse = @(
                @{ Domain = 'atr.example.com'; Id = 'id-3'; Name = 'Member001' }
            )
        }

        $members = @(
            Get-GovernanceConfiguredMemberMetadata `
                -ConfigurationPath $path `
                -GoverningTenantFqdn 'master.example.com'
        )

        $members.MemberTenantFqdn | Should -Be @('bank.example.com', 'fallback.example.com', 'atr.example.com')
        $members.MemberName | Should -Be @('Member002', 'fallback.example.com', 'Member001')
        $members.Prefix | Should -Be @('Bnk', 'Bnk', 'Atr')
        $members.Order | Should -Be @(1, 2, 3)
    }
}

Describe 'Get-ManagedTemplate' {
    BeforeAll {
        function Read-Template {
            param([string] $Prefix = 'Bnk')

            return @(Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-ManagedTemplate -Prefix $Prefix -Statistic $script:Statistic
                })
        }

        function Set-TemplateList {
            param([object[]] $Template)

            $script:Pages[$script:PolicyTemplatesEndpoint] = [pscustomobject]@{ value = $Template }
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:GraphCalls = [System.Collections.Generic.List[object]]::new()
        $script:Pages = @{}
        $script:Statistic = @{}
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        Mock Invoke-AzureApiRequest {}
        Mock Invoke-Graph {
            $script:GraphCalls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri })

            return $script:Pages[$Uri]
        }
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    It 'keeps Bnk-Tier0-01, Bnk-Tier1-02 and bnk-tier1-03 and drops Atr-Tier0-01, Demo-Tier0-01, default and Bnk-Legacy' {
        Set-TemplateList -Template @(
            New-RawTemplate -Name 'Bnk-Tier0-01'
            New-RawTemplate -Name 'Bnk-Tier1-02'
            New-RawTemplate -Name 'bnk-tier1-03'
            New-RawTemplate -Name 'Atr-Tier0-01'
            New-RawTemplate -Name 'Demo-Tier0-01'
            New-RawTemplate -Name 'default' -Id 'default'
            New-RawTemplate -Name 'Bnk-Legacy'
        )

        $found = Read-Template -Prefix 'Bnk'

        $found.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02', 'bnk-tier1-03')
        $script:Statistic.Managed | Should -Be 3
        $script:Statistic.OtherGroup | Should -Be 2
        $script:Statistic.UnmanagedPrefix | Should -Be 1
        $script:Statistic.DefaultSkipped | Should -Be 1
    }

    It 'excludes the template with the ID default even when its name looks managed' {
        Set-TemplateList -Template @(
            New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'default'
            New-RawTemplate -Name 'Bnk-Tier0-02'
        )

        $found = Read-Template

        $found.DisplayName | Should -Be @('Bnk-Tier0-02')
        $script:Statistic.DefaultSkipped | Should -Be 1
    }

    It 'lists every template it read, also those of other groups, unmanaged names and default, when asked for them' {
        Set-TemplateList -Template @(
            New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'bnk-1'
            New-RawTemplate -Name 'Atr-Tier0-01' -Id 'atr-1'
            New-RawTemplate -Name 'Bnk-Legacy' -Id 'legacy-1'
            New-RawTemplate -Name 'default' -Id 'default'
        )
        $all = [System.Collections.Generic.List[object]]::new()

        $found = @(Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Get-ManagedTemplate -Prefix 'Bnk' -AllTemplate $all
            })

        $found.Id | Should -Be @('bnk-1')
        $all.Id | Should -Be @('bnk-1', 'atr-1', 'legacy-1', 'default')
        $all.DisplayName | Should -Be @('Bnk-Tier0-01', 'Atr-Tier0-01', 'Bnk-Legacy', 'default')
    }

    It 'logs the name <Name> as WARN Nicht verwaltet and does not return it' -ForEach @(
        @{ Name = 'Bnk-Tier-Test' }
        @{ Name = 'Bnk-Legacy' }
        @{ Name = 'Bnk-Tier0-Global' }
        @{ Name = 'Bnk-Tier0-01-alt' }
        @{ Name = 'bnk-tier0' }
    ) {
        Set-TemplateList -Template @((New-RawTemplate -Name 'Bnk-Tier0-01'), (New-RawTemplate -Name $Name))

        $found = Read-Template

        $found.DisplayName | Should -Be @('Bnk-Tier0-01')
        $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
        $warnings.Count | Should -Be 1
        $warnings[0].Message | Should -Match '^Nicht verwaltet: '
        $warnings[0].Message | Should -Match ([regex]::Escape("'$Name'"))
        $script:Statistic.UnmanagedPrefix | Should -Be 1
    }

    It 'does not warn about templates of other groups or about default and only counts them' {
        Set-TemplateList -Template @(
            New-RawTemplate -Name 'Bnk-Tier0-01'
            New-RawTemplate -Name 'Atr-Tier0-01'
            New-RawTemplate -Name 'Rss-Tier1-01'
            New-RawTemplate -Name 'Demo-Tier0-01'
            New-RawTemplate -Name 'default' -Id 'default'
        )

        $null = Read-Template

        $script:Logged.Count | Should -Be 0
        $script:Statistic.OtherGroup | Should -Be 3
    }

    It 'converts the version text <Raw> to the integer <Expected>' -ForEach @(
        @{ Raw = '3'; Expected = 3 }
        @{ Raw = '12'; Expected = 12 }
        @{ Raw = '1.0'; Expected = 1 }
        @{ Raw = 7; Expected = 7 }
    ) {
        Set-TemplateList -Template @(New-RawTemplate -Name 'Bnk-Tier0-01' -Version $Raw)

        $found = Read-Template

        $found[0].Version | Should -BeOfType ([int])
        $found[0].Version | Should -Be $Expected
        $script:Logged.Count | Should -Be 0
    }

    It 'leaves the version empty and warns when it is no whole number: <Raw>' -ForEach @(
        @{ Raw = '1.5' }
        @{ Raw = 'abc' }
        @{ Raw = '' }
        @{ Raw = '99999999999' }
    ) {
        Set-TemplateList -Template @(New-RawTemplate -Name 'Bnk-Tier0-01' -Version $Raw)

        $found = Read-Template

        @($found).Count | Should -Be 1
        $found[0].Version | Should -BeNullOrEmpty
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Bnk-Tier0-01*Version*keine ganze Zahl*" }).Count | Should -Be 1
    }

    It 'reports tier and part as integers and sorts by tier and then by part numerically' {
        Set-TemplateList -Template @(
            New-RawTemplate -Name 'Bnk-Tier10-01'
            New-RawTemplate -Name 'Bnk-Tier2-01'
            New-RawTemplate -Name 'Bnk-Tier1-02'
            New-RawTemplate -Name 'Bnk-Tier1-10'
            New-RawTemplate -Name 'Bnk-Tier1-01'
            New-RawTemplate -Name 'Bnk-Tier1-9'
            New-RawTemplate -Name 'Bnk-Tier0-02'
            New-RawTemplate -Name 'Bnk-Tier0-01'
        )

        $found = Read-Template

        $found.DisplayName | Should -Be @(
            'Bnk-Tier0-01', 'Bnk-Tier0-02', 'Bnk-Tier1-01', 'Bnk-Tier1-02', 'Bnk-Tier1-9', 'Bnk-Tier1-10', 'Bnk-Tier2-01', 'Bnk-Tier10-01'
        )
        $found.Tier | Should -Be @(0, 0, 1, 1, 1, 1, 2, 10)
        $found.Part | Should -Be @(1, 2, 1, 2, 9, 10, 1, 1)
        $found[0].Tier | Should -BeOfType ([int])
        $found[0].Part | Should -BeOfType ([int])
    }

    It 'combines the pages of the list' {
        $next = $script:PolicyTemplatesEndpoint + '?$skiptoken=2'
        $script:Pages[$script:PolicyTemplatesEndpoint] = [pscustomobject]@{
            value             = @((New-RawTemplate -Name 'Bnk-Tier1-01'), (New-RawTemplate -Name 'Atr-Tier0-01'))
            '@odata.nextLink' = $next
        }
        $script:Pages[$next] = [pscustomobject]@{
            value = @((New-RawTemplate -Name 'Bnk-Tier0-01'), (New-RawTemplate -Name 'bnk-tier1-02'))
        }

        $found = Read-Template

        $found.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-01', 'bnk-tier1-02')
        $script:GraphCalls.Uri | Should -Be @($script:PolicyTemplatesEndpoint, $next)
        $script:Statistic.OtherGroup | Should -Be 1
    }

    It 'reads and classifies every managed prefix with one paginated inventory retrieval' {
        $next = $script:PolicyTemplatesEndpoint + '?$skiptoken=2'
        $script:Pages[$script:PolicyTemplatesEndpoint] = [pscustomobject]@{
            value             = @(
                (New-RawTemplate -Name 'Bnk-Tier1-01')
                (New-RawTemplate -Name 'Atr-Tier2-02')
            )
            '@odata.nextLink' = $next
        }
        $script:Pages[$next] = [pscustomobject]@{
            value = @(
                (New-RawTemplate -Name 'Rss-Tier0-01')
                (New-RawTemplate -Name 'default' -Id 'default')
            )
        }

        $found = @(
            Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Get-MasterGovernanceTemplate -GoverningTenantFqdn 'master.example.com'
            }
        )

        $found.DisplayName | Should -Be @('Bnk-Tier1-01', 'Atr-Tier2-02', 'Rss-Tier0-01')
        $script:GraphCalls.Uri | Should -Be @($script:PolicyTemplatesEndpoint, $next)
    }

    It 'counts the role assignments and the applications, also for empty and missing lists' {
        Set-TemplateList -Template @(
            New-RawTemplate -Name 'Bnk-Tier0-01' -Roles 3 -Applications 2
            New-RawTemplate -Name 'Bnk-Tier0-02' -Roles 0 -Applications 0
            [pscustomobject]@{ id = 'a'; displayName = 'Bnk-Tier0-03' }
            [pscustomobject]@{ id = 'b'; displayName = 'Bnk-Tier0-04'; delegatedAdministrationRoleAssignments = $null; multiTenantApplicationsToProvision = $null }
            New-RawTemplate -Name 'Bnk-Tier0-05' -Roles 1 -Applications 1
        )

        $found = Read-Template

        $found.RoleCount | Should -Be @(3, 0, 0, 0, 1)
        $found.ApplicationCount | Should -Be @(2, 0, 0, 0, 1)
        $found[2].RoleAssignmentsAvailable | Should -BeFalse
        $found[2].RoleAssignmentsState | Should -BeExactly 'Unavailable'
        $found[2].RoleAssignmentsIssue | Should -Match 'nicht geliefert'
        $found[3].ApplicationAssignmentsAvailable | Should -BeFalse
        $found[3].ApplicationAssignmentsState | Should -BeExactly 'Unavailable'
    }

    It 'preserves the template summary, complete metadata and both nested Graph assignment collections' {
        $rawTemplate = New-RawTemplate -Name 'Bnk-Tier1-02' -Id 'template-1' -Version '4' -Roles 2 -Applications 1
        $rawTemplate.description = 'Verwaltetes Banktemplate'
        $rawTemplate | Add-Member -MemberType NoteProperty -Name 'futureGraphField' -Value 'preserved'
        Set-TemplateList -Template @($rawTemplate)

        $found = Read-Template

        $found[0].PSObject.Properties.Name | Should -Be @(
            'Id'
            'DisplayName'
            'Description'
            'Version'
            'Tier'
            'Part'
            'RoleCount'
            'ApplicationCount'
            'RoleAssignmentsAvailable'
            'RoleAssignmentsState'
            'RoleAssignmentsIssue'
            'ApplicationAssignmentsAvailable'
            'ApplicationAssignmentsState'
            'ApplicationAssignmentsIssue'
            'delegatedAdministrationRoleAssignments'
            'multiTenantApplicationsToProvision'
            'OriginalObject'
        )
        $found[0].Id | Should -Be 'template-1'
        $found[0].Description | Should -BeExactly 'Verwaltetes Banktemplate'
        $found[0].RoleAssignmentsAvailable | Should -BeTrue
        $found[0].ApplicationAssignmentsAvailable | Should -BeTrue
        @($found[0].delegatedAdministrationRoleAssignments).Count | Should -Be 2
        @($found[0].multiTenantApplicationsToProvision).Count | Should -Be 1
        $found[0].delegatedAdministrationRoleAssignments[0].roleTemplates[0].name | Should -BeExactly 'Rolle 1'
        $found[0].multiTenantApplicationsToProvision[0].displayName | Should -BeExactly 'App 1'
        [object]::ReferenceEquals($found[0].OriginalObject, $rawTemplate) | Should -BeTrue
        $found[0].OriginalObject.futureGraphField | Should -BeExactly 'preserved'
    }

    It 'excludes malformed assignment collections from normal counts and records their availability issue' {
        $rawTemplate = New-RawTemplate -Name 'Bnk-Tier1-02'
        $rawTemplate.delegatedAdministrationRoleAssignments = 'not-an-assignment'
        $rawTemplate.multiTenantApplicationsToProvision = @(42)
        Set-TemplateList -Template @($rawTemplate)

        $found = Read-Template

        $found[0].RoleCount | Should -Be 0
        $found[0].ApplicationCount | Should -Be 0
        $found[0].RoleAssignmentsAvailable | Should -BeFalse
        $found[0].RoleAssignmentsState | Should -BeExactly 'Malformed'
        $found[0].ApplicationAssignmentsAvailable | Should -BeFalse
        $found[0].ApplicationAssignmentsState | Should -BeExactly 'Malformed'
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Malformed*' }).Count |
            Should -Be 2
    }

    It 'excludes a managed-looking template with an invalid ID and reports malformed data' {
        $valid = New-RawTemplate -Name 'Bnk-Tier1-01' -Id 'valid-template'
        $invalid = New-RawTemplate -Name 'Bnk-Tier1-02'
        $invalid.id = 'invalid/template'
        Set-TemplateList -Template @($valid, $invalid)

        $found = Read-Template

        $found.DisplayName | Should -Be @('Bnk-Tier1-01')
        $script:Statistic.Malformed | Should -Be 1
        @($script:Logged | Where-Object {
                $_.Level -eq 'WARN' -and
                $_.Message -like '*Fehlerhafte Template-Daten*Bnk-Tier1-02*'
            }).Count | Should -Be 1
    }

    It 'masks regex characters of the prefix' {
        Set-TemplateList -Template @((New-RawTemplate -Name 'Bxk-Tier0-01'), (New-RawTemplate -Name 'B.k-Tier0-01'))

        $found = Read-Template -Prefix 'B.k'

        $found.DisplayName | Should -Be @('B.k-Tier0-01')
        $script:Statistic.OtherGroup | Should -Be 1
    }

    It 'returns nothing and counts zero for an empty list' {
        Set-TemplateList -Template @()

        $found = Read-Template

        @($found).Count | Should -Be 0
        $script:Statistic.Managed | Should -Be 0
        $script:Statistic.OtherGroup | Should -Be 0
    }

    It 'sends exactly one GET to the policy template endpoint and nothing else' {
        Set-TemplateList -Template @(New-RawTemplate -Name 'Bnk-Tier0-01')

        $null = Read-Template

        $script:GraphCalls.Count | Should -Be 1
        $script:GraphCalls[0].Method | Should -Be 'GET'
        $script:GraphCalls[0].Uri | Should -Be 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates'
        Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
    }

    It 'stops outside of Use-GovernanceSession and in the session of a Member, without a call' {
        { Get-ManagedTemplate -Prefix 'Bnk' } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'
        {
            Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Get-ManagedTemplate -Prefix 'Bnk' }
        } | Should -Throw -ExpectedMessage '*gehört in die Master-Sitzung*'

        $script:GraphCalls.Count | Should -Be 0
    }
}

Describe 'Invoke-TemplateDiscovery' {
    BeforeAll {
        function Invoke-Discovery {
            param([object[]] $Plan)

            Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-TemplateDiscovery -Plan $Plan -Assignment $script:Assignment
            }
        }

        function Get-LoggedMessage {
            return @($script:Logged | ForEach-Object { $_.Message })
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:GraphCalls = [System.Collections.Generic.List[object]]::new()
        $script:Templates = @(
            New-RawTemplate -Name 'Bnk-Tier1-02' -Version '3' -Roles 2 -Applications 1
            New-RawTemplate -Name 'Bnk-Tier0-01' -Version '12' -Roles 4
            New-RawTemplate -Name 'Atr-Tier0-01'
            New-RawTemplate -Name 'Rss-Tier0-01' -Roles 1
            New-RawTemplate -Name 'Bnk-Legacy'
            New-RawTemplate -Name 'default' -Id 'default'
        )
        $script:Assignment = @{
            'bank1.example.com'     = [pscustomobject]@{ Group = 'tenantGroupBank'; Prefix = 'Bnk'; Error = '' }
            'bank2.example.com'     = [pscustomobject]@{ Group = 'tenantGroupBank'; Prefix = 'Bnk'; Error = '' }
            'inhouse1.example.com'  = [pscustomobject]@{ Group = 'tenantGroupInhouse'; Prefix = 'Atr'; Error = '' }
            'resource1.example.com' = [pscustomobject]@{ Group = 'tenantGroupResource'; Prefix = 'Rss'; Error = '' }
            'nogroup.example.com'   = [pscustomobject]@{ Group = ''; Prefix = ''; Error = 'Der Member ist keiner Gruppe zugeordnet.' }
        }
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        Mock Invoke-Graph {
            $script:GraphCalls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri })

            return [pscustomobject]@{ value = $script:Templates }
        }
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    It 'prints one table per Member with the agreed columns, sorted, and the four counts' {
        $plans = @((New-TestPlan -Fqdn 'bank1.example.com'), (New-TestPlan -Fqdn 'bank2.example.com'))

        Invoke-Discovery -Plan $plans

        $lines = Get-LoggedMessage
        $header = '^Member\s+Group\s+Prefix\s+Template\s+Version\s+Tier\s+Assignments\s+Applications$'
        $tier0 = '^{0}\s+tenantGroupBank\s+Bnk\s+Bnk-Tier0-01\s+12\s+0\s+4\s+0$'
        $tier1 = '^{0}\s+tenantGroupBank\s+Bnk\s+Bnk-Tier1-02\s+3\s+1\s+2\s+1$'

        @($lines | Where-Object { $_ -match $header }).Count | Should -Be 2
        @($lines | Where-Object { $_ -eq 'Template-Plan für bank1.example.com (Gruppe tenantGroupBank, Präfix Bnk); es wird nichts gesendet:' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq 'Template-Plan für bank2.example.com (Gruppe tenantGroupBank, Präfix Bnk); es wird nichts gesendet:' }).Count | Should -Be 1

        foreach ($member in 'bank1\.example\.com', 'bank2\.example\.com') {
            $first = @(for ($index = 0; $index -lt $lines.Count; $index++) { if ($lines[$index] -match ($tier0 -f $member)) { $index } })
            $second = @(for ($index = 0; $index -lt $lines.Count; $index++) { if ($lines[$index] -match ($tier1 -f $member)) { $index } })

            $first.Count | Should -Be 1
            $second | Should -Be ($first[0] + 1)
        }

        $counts = 'Templates im Master für Präfix Bnk: verwaltet: 2, ignoriert (andere Gruppen): 2, nicht verwaltet (Name mit Präfix): 1, default übersprungen: 1.'
        @($lines | Where-Object { $_ -eq $counts }).Count | Should -Be 2
    }

    It 'gives the plan of the Member group, prefix and templates and leaves its error empty' {
        $plan = New-TestPlan -Fqdn 'bank1.example.com'

        Invoke-Discovery -Plan @($plan)

        $plan.Group | Should -Be 'tenantGroupBank'
        $plan.Prefix | Should -BeExactly 'Bnk'
        $plan.Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
        $plan.Error | Should -BeNullOrEmpty
    }

    It 'gives every plan all templates of the Master as known templates, also those of other groups, unmanaged names and default' {
        $plan = New-TestPlan -Fqdn 'bank1.example.com'

        Invoke-Discovery -Plan @($plan)

        @($plan.KnownTemplates).Count | Should -Be 6
        $plan.KnownTemplates.DisplayName | Should -Contain 'Atr-Tier0-01'
        $plan.KnownTemplates.DisplayName | Should -Contain 'Rss-Tier0-01'
        $plan.KnownTemplates.DisplayName | Should -Contain 'Bnk-Legacy'
        $plan.KnownTemplates.Id | Should -Contain 'default'
        @($plan.Templates).Count | Should -Be 2
    }

    It 'reads each prefix once and gives every group its own templates' {
        $plans = @(
            New-TestPlan -Fqdn 'bank1.example.com'
            New-TestPlan -Fqdn 'bank2.example.com'
            New-TestPlan -Fqdn 'resource1.example.com'
            New-TestPlan -Fqdn 'inhouse1.example.com'
        )

        Invoke-Discovery -Plan $plans

        Should -Invoke Invoke-Graph -Times 3 -Exactly
        @($script:GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        @($script:GraphCalls | Where-Object { $_.Uri -ne $script:PolicyTemplatesEndpoint }).Count | Should -Be 0
        $plans[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
        $plans[1].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
        $plans[2].Templates.DisplayName | Should -Be @('Rss-Tier0-01')
        $plans[3].Templates.DisplayName | Should -Be @('Atr-Tier0-01')
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like 'Nicht verwaltet*Bnk-Legacy*' }).Count | Should -Be 1
    }

    It 'fails a Member whose group has no managed templates with the agreed message and still prints the counts' {
        $script:Templates = @((New-RawTemplate -Name 'Atr-Tier0-01'), (New-RawTemplate -Name 'Bnk-Tier0-Global'))
        $plan = New-TestPlan -Fqdn 'bank1.example.com'
        $message = 'Für die Tenant-Gruppe tenantGroupBank (Präfix Bnk) wurden keine Templates gefunden. Zuerst New-GovernancePolicyTemplate.ps1 ausführen.'

        Invoke-Discovery -Plan @($plan)

        $plan.Error | Should -BeExactly $message
        @($plan.Templates).Count | Should -Be 0
        $lines = Get-LoggedMessage
        @($lines | Where-Object { $_ -eq 'Templates im Master für Präfix Bnk: verwaltet: 0, ignoriert (andere Gruppen): 1, nicht verwaltet (Name mit Präfix): 1, default übersprungen: 0.' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -match '^Member\s+Group\s+Prefix' }).Count | Should -Be 0
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -eq "bank1.example.com: $message" }).Count | Should -Be 1
    }

    It 'fails a Member without a unique group with the resolution message and reads nothing for it' {
        $plan = New-TestPlan -Fqdn 'nogroup.example.com'

        Invoke-Discovery -Plan @($plan)

        $plan.Error | Should -BeExactly 'Der Member ist keiner Gruppe zugeordnet.'
        @($plan.Templates).Count | Should -Be 0
        Should -Invoke Invoke-Graph -Times 0 -Exactly
        @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like 'nogroup.example.com: *' }).Count | Should -Be 1
    }

    It 'leaves a Member that has already failed alone' {
        $plan = New-TestPlan -Fqdn 'bank1.example.com' -PlanError 'schon fehlgeschlagen'

        Invoke-Discovery -Plan @($plan)

        $plan.Error | Should -Be 'schon fehlgeschlagen'
        $plan.Group | Should -BeNullOrEmpty
        Should -Invoke Invoke-Graph -Times 0 -Exactly
        $script:Logged.Count | Should -Be 0
    }

    It 'stops when a Member has no group assignment at all' {
        { Invoke-Discovery -Plan @((New-TestPlan -Fqdn 'unlisted.example.com')) } |
            Should -Throw -ExpectedMessage "*'unlisted.example.com' liegt keine Zuordnung*"
    }

    It 'passes a read error on and changes no plan' {
        Mock Invoke-Graph { throw (New-TestGraphError -StatusCode 403) }
        $plan = New-TestPlan -Fqdn 'bank1.example.com'

        { Invoke-Discovery -Plan @($plan) } | Should -Throw

        $plan.Error | Should -BeNullOrEmpty
        @($plan.Templates).Count | Should -Be 0
    }

    It 'stops outside of Use-GovernanceSession and in the session of a Member, without a call' {
        { Invoke-TemplateDiscovery -Plan @((New-TestPlan)) -Assignment $script:Assignment } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'
        {
            Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                Invoke-TemplateDiscovery -Plan @((New-TestPlan)) -Assignment $script:Assignment
            }
        } | Should -Throw -ExpectedMessage '*gehört in die Master-Sitzung*'

        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }
}

Describe 'Get-ReconciliationPlan' {
    BeforeAll {
        function Get-Plan {
            param(
                [object[]] $Template,

                [object[]] $Known = @(),

                [object[]] $Relationship = @(),

                [object[]] $Request = @()
            )

            return Get-ReconciliationPlan -Template $Template -KnownTemplate $Known -Relationship $Relationship -Request $Request
        }
    }

    BeforeEach {
        $script:T0 = New-ManagedTemplate -Name 'Bnk-Tier0-01' -Id 't0' -Version 3 -Roles 2
        $script:T1 = New-ManagedTemplate -Name 'Bnk-Tier1-01' -Id 't1' -Version 5 -Roles 1 -Applications 1
    }

    It 'classifies a template without an active relationship as Missing and asks for a request' {
        $plan = Get-Plan -Template @($script:T0, $script:T1)

        $plan.Missing.Id | Should -Be @('t0', 't1')
        $plan.Work.Kind | Should -Be @('Missing', 'Missing')
        $plan.Work.Template.Id | Should -Be @('t0', 't1')
        @($plan.Stale).Count + @($plan.Current).Count + @($plan.PendingRequest).Count + @($plan.Orphan).Count | Should -Be 0
    }

    It 'compares the version of the snapshot with the one of the template as numbers: template <TemplateVersion>, snapshot <SnapshotVersion> is <Expected>' -ForEach @(
        @{ TemplateVersion = 3; SnapshotVersion = 3; Expected = 'Current' }
        @{ TemplateVersion = '3'; SnapshotVersion = 3; Expected = 'Current' }
        @{ TemplateVersion = 3; SnapshotVersion = '3'; Expected = 'Current' }
        @{ TemplateVersion = 3; SnapshotVersion = '3.0'; Expected = 'Current' }
        @{ TemplateVersion = 10; SnapshotVersion = '10'; Expected = 'Current' }
        @{ TemplateVersion = 10; SnapshotVersion = 9; Expected = 'Stale' }
        @{ TemplateVersion = 2; SnapshotVersion = '10'; Expected = 'Stale' }
        @{ TemplateVersion = 3; SnapshotVersion = 2; Expected = 'Stale' }
        @{ TemplateVersion = 3; SnapshotVersion = 4; Expected = 'Stale' }
        @{ TemplateVersion = 3; SnapshotVersion = $null; Expected = 'Stale' }
        @{ TemplateVersion = $null; SnapshotVersion = 3; Expected = 'Stale' }
        @{ TemplateVersion = $null; SnapshotVersion = $null; Expected = 'Stale' }
    ) {
        $versioned = New-ManagedTemplate -Name 'Bnk-Tier0-01' -Id 't0' -Version $TemplateVersion
        $relationship = New-RawRelationship -PolicyId 't0' -Version $SnapshotVersion

        $plan = Get-Plan -Template @($versioned) -Relationship @($relationship)

        @($plan.$Expected).Count | Should -Be 1
        @($plan.Work).Count | Should -Be $(if ($Expected -eq 'Stale') { 1 } else { 0 })
        @($plan.Missing).Count | Should -Be 0
    }

    It 'gives a Stale template its existing relationship and the kind Stale in the work list' {
        $relationship = New-RawRelationship -Id 'old-1' -PolicyId 't0' -Version 2

        $plan = Get-Plan -Template @($script:T0) -Relationship @($relationship)

        $plan.Stale.Template.Id | Should -Be @('t0')
        $plan.Stale.Relationship.id | Should -Be @('old-1')
        $plan.Work.Kind | Should -Be @('Stale')
        $plan.Work.Relationship.id | Should -Be @('old-1')
    }

    It 'counts a template as Current when any active relationship has its version, and as Stale when all are older' {
        $both = @((New-RawRelationship -Id 'old' -PolicyId 't0' -Version 2), (New-RawRelationship -Id 'new' -PolicyId 't0' -Version 3))
        $older = @((New-RawRelationship -PolicyId 't0' -Version 1), (New-RawRelationship -PolicyId 't0' -Version 2))

        (Get-Plan -Template @($script:T0) -Relationship $both).Current.Relationship.id | Should -Be @('new')
        @((Get-Plan -Template @($script:T0) -Relationship $older).Stale).Count | Should -Be 1
    }

    It 'matches the policyId and the template ID without regard to case' {
        $plan = Get-Plan -Template @($script:T0) -Relationship @((New-RawRelationship -PolicyId 'T0' -Version 3))

        @($plan.Current).Count | Should -Be 1
    }

    It 'asks for no second request when one is pending: a Missing template and a Stale one are PendingRequest' {
        $requests = @(
            ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'p0' -PolicyId 't0')
            ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'p1' -PolicyId 't1')
        )
        $plan = Get-Plan -Template @($script:T0, $script:T1) -Relationship @((New-RawRelationship -PolicyId 't1' -Version 1)) -Request $requests

        $plan.PendingRequest.Template.Id | Should -Be @('t0', 't1')
        $plan.PendingRequest.Request.Id | Should -Be @('p0', 'p1')
        @($plan.Missing).Count + @($plan.Stale).Count + @($plan.Work).Count | Should -Be 0
    }

    It 'leaves a pending request for another template and one for a Current template out of the plan' {
        $requests = @(
            ConvertTo-GovernanceRequestObject -Item (New-RawRequest -PolicyId 'someone-else')
            ConvertTo-GovernanceRequestObject -Item (New-RawRequest -PolicyId 't0')
        )
        $plan = Get-Plan -Template @($script:T0, $script:T1) -Relationship @((New-RawRelationship -PolicyId 't0' -Version 3)) -Request $requests

        $plan.Current.Template.Id | Should -Be @('t0')
        $plan.Missing.Id | Should -Be @('t1')
        @($plan.PendingRequest).Count | Should -Be 0
    }

    It 'reports a relationship whose policyId matches no template at all as Orphan and plans no work for it' {
        $known = @([pscustomobject]@{ Id = 'atr-1'; DisplayName = 'Atr-Tier0-01' })

        $plan = Get-Plan -Template @($script:T0) -Known $known -Relationship @((New-RawRelationship -Id 'gone' -PolicyId 'deleted-template' -Version 1))

        $plan.Orphan.id | Should -Be @('gone')
        @($plan.OtherGroup).Count | Should -Be 0
        $plan.Work.Template.Id | Should -Be @('t0')
    }

    It 'reports a relationship to a template of another group or with an unmanaged name as OtherGroup and not as Orphan' {
        $known = @(
            [pscustomobject]@{ Id = 'atr-1'; DisplayName = 'Atr-Tier0-01' }
            [pscustomobject]@{ Id = 'legacy-1'; DisplayName = 'Bnk-Legacy' }
        )
        $relationships = @((New-RawRelationship -Id 'o1' -PolicyId 'atr-1'), (New-RawRelationship -Id 'o2' -PolicyId 'legacy-1'))

        $plan = Get-Plan -Template @($script:T0) -Known $known -Relationship $relationships

        $plan.OtherGroup.id | Should -Be @('o1', 'o2')
        @($plan.Orphan).Count | Should -Be 0
    }

    It 'ignores a relationship to the default template everywhere' {
        $known = @([pscustomobject]@{ Id = 'default'; DisplayName = 'default' })

        $plan = Get-Plan -Template @($script:T0) -Known $known -Relationship @((New-RawRelationship -PolicyId 'default' -Version 1))

        @($plan.Orphan).Count + @($plan.OtherGroup).Count + @($plan.Current).Count + @($plan.Stale).Count + @($plan.Empty).Count | Should -Be 0
        $plan.Missing.Id | Should -Be @('t0')
    }

    It 'ignores a relationship that is not active or was added by addOnTenant' {
        $relationships = @(
            New-RawRelationship -PolicyId 't0' -Version 3 -Status 'terminated'
            New-RawRelationship -PolicyId 't0' -Version 3 -Status 'terminationRequestedByGoverningTenant'
            New-RawRelationship -PolicyId 't0' -Version 3 -CreatedType 'addOnTenant'
            New-RawRelationship -PolicyId 'deleted-template' -Version 1 -Status 'terminated'
        )

        $plan = Get-Plan -Template @($script:T0) -Relationship $relationships

        $plan.Missing.Id | Should -Be @('t0')
        @($plan.Current).Count + @($plan.Orphan).Count | Should -Be 0
    }

    It 'reports a relationship to a template without assignments and applications as Empty and does not renew it, whatever its version' {
        $emptyTemplate = New-ManagedTemplate -Name 'Bnk-Tier2-01' -Id 't2' -Version 7 -Roles 0 -Applications 0
        $relationship = New-RawRelationship -Id 'empty-1' -PolicyId 't2' -Version 1

        $plan = Get-Plan -Template @($emptyTemplate) -Relationship @($relationship)

        $plan.Empty.Template.Id | Should -Be @('t2')
        $plan.Empty.Relationship.id | Should -Be @('empty-1')
        @($plan.Work).Count + @($plan.Stale).Count + @($plan.Current).Count | Should -Be 0
    }

    It 'does not call a template Empty that has <Roles> assignments and <Applications> applications' -ForEach @(
        @{ Roles = 1; Applications = 0 }
        @{ Roles = 0; Applications = 1 }
    ) {
        $partial = New-ManagedTemplate -Name 'Bnk-Tier2-01' -Id 't2' -Version 7 -Roles $Roles -Applications $Applications

        $plan = Get-Plan -Template @($partial) -Relationship @((New-RawRelationship -PolicyId 't2' -Version 1))

        @($plan.Empty).Count | Should -Be 0
        $plan.Stale.Template.Id | Should -Be @('t2')
    }

    It 'does not ask for a request for an empty template without a relationship' {
        $emptyTemplate = New-ManagedTemplate -Name 'Bnk-Tier2-01' -Id 't2' -Version 7 -Roles 0 -Applications 0

        $plan = Get-Plan -Template @($emptyTemplate, $script:T0)

        $plan.EmptyTemplate.Id | Should -Be @('t2')
        $plan.Work.Template.Id | Should -Be @('t0')
        @($plan.Missing).Count | Should -Be 1
    }

    It 'keeps the work in the order of the templates and gives every entry its kind' {
        $relationship = New-RawRelationship -PolicyId 't1' -Version 1

        $plan = Get-Plan -Template @($script:T1, $script:T0) -Relationship @($relationship)

        $plan.Work.Template.Id | Should -Be @('t1', 't0')
        $plan.Work.Kind | Should -Be @('Stale', 'Missing')
    }

    It 'plans nothing without templates, and reads nothing and sends nothing' {
        Mock Invoke-Graph {}

        $plan = Get-Plan -Template @() -Relationship @((New-RawRelationship -PolicyId 'deleted-template'))

        @($plan.Work).Count | Should -Be 0
        $plan.Orphan.Count | Should -Be 1
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }
}

Describe 'Phase 2 Graph functions' {
    BeforeAll {
        function Invoke-Phase2Call {
            param([string] $Name)

            $template = New-ManagedTemplate -Name 'Bnk-Tier0-01' -Id 't0'
            $work = @([pscustomobject]@{ Template = $template; Kind = 'Missing' })
            $item = [pscustomobject]@{ Template = $template; Kind = 'Missing'; RequestId = 'r1'; ExpectedVersion = 3 }

            switch ($Name) {
                'Get-GovernanceRequest' { Get-GovernanceRequest -Kind Master -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId }
                'New-GovernanceRequest' { New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0' }
                'Approve-GovernanceRequest' { Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com' -Confirm:$false }
                'Invoke-RequestCreation' { Invoke-RequestCreation -Work $work -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com' }
                'Invoke-RequestAcceptance' { Invoke-RequestAcceptance -Sent @($item) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com' -TimeoutSeconds 0 }
                'Confirm-AcceptedRelationship' { Confirm-AcceptedRelationship -Accepted @($item) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 0 }
            }
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:Posts = [System.Collections.Generic.List[object]]::new()
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        Mock Invoke-AzureApiRequest {}
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    Context 'session guards' {
        It '<_> stops outside of Use-GovernanceSession and sends nothing' -ForEach @(
            'Get-GovernanceRequest'
            'New-GovernanceRequest'
            'Approve-GovernanceRequest'
            'Invoke-RequestCreation'
            'Invoke-RequestAcceptance'
            'Confirm-AcceptedRelationship'
        ) {
            $script:CallName = $_

            { Invoke-Phase2Call -Name $script:CallName } | Should -Throw -ExpectedMessage '*Use-GovernanceSession*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It '<_> stops in the session of a Member, because it belongs to the Master' -ForEach @(
            'Get-GovernanceRequest'
            'New-GovernanceRequest'
            'Invoke-RequestCreation'
            'Confirm-AcceptedRelationship'
        ) {
            $script:CallName = $_

            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Invoke-Phase2Call -Name $script:CallName } } |
                Should -Throw -ExpectedMessage '*gehört in die Master-Sitzung*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It '<_> stops in the session of the Master, because it belongs to the Member' -ForEach @(
            'Approve-GovernanceRequest'
            'Invoke-RequestAcceptance'
        ) {
            $script:CallName = $_

            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { Invoke-Phase2Call -Name $script:CallName } } |
                Should -Throw -ExpectedMessage '*gehört in die Member-Sitzung*'

            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
        }

        It 'Get-GovernanceRequest -Kind Member stops in the session of the Master' {
            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-GovernanceRequest -Kind Member -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId
                }
            } | Should -Throw -ExpectedMessage '*gehört in die Member-Sitzung*'
        }
    }

    Context 'Get-GovernanceRequest' {
        BeforeEach {
            $script:Items = @(
                New-RawRequest -Id 'ok' -PolicyId 't0'
                New-RawRequest -Id 'expired' -PolicyId 't0' -ExpiresInDays -1
                New-RawRequest -Id 'accepted' -PolicyId 't0' -Status 'accepted'
                New-RawRequest -Id 'rejected' -PolicyId 't0' -Status 'rejected'
                New-RawRequest -Id 'other-master' -PolicyId 't0' -Governing '00000000-0000-0000-0000-0000000000c3'
                New-RawRequest -Id 'other-member' -PolicyId 't0' -Governed '00000000-0000-0000-0000-0000000000c3'
            )
            Mock Get-GraphCollection { $script:RequestedUri = $Uri; $script:Items }
        }

        It 'filters on the governed tenant on the server and on both tenants on the client, and returns every status without -PendingOnly' {
            $found = @(Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-GovernanceRequest -Kind Master -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId
                })

            $found.Id | Should -Be @('ok', 'expired', 'accepted', 'rejected')
            [uri]::UnescapeDataString($script:RequestedUri) |
                Should -Be ('{0}?$filter=governedTenantId eq ''{1}''' -f $script:RequestsEndpoint, $script:MemberId)
        }

        It 'keeps only pending requests that have not expired with -PendingOnly and reads them in the Member as well' {
            $found = @(Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Get-GovernanceRequest -Kind Member -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId -PendingOnly
                })

            $found.Id | Should -Be @('ok')
            $found[0].PolicyId | Should -Be 't0'
            $found[0].Version | Should -Be 3
        }

        It 'treats a pending request without an expiry as not expired' {
            $noExpiry = New-RawRequest -Id 'no-expiry' -PolicyId 't0'
            $noExpiry.PSObject.Properties.Remove('expirationDateTime')
            $script:Items = @($noExpiry)

            $found = @(Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-GovernanceRequest -Kind Master -GoverningTenantId $script:MasterId -GovernedTenantId $script:MemberId -PendingOnly
                })

            $found.Id | Should -Be @('no-expiry')
            $found[0].ExpirationUtc | Should -BeNullOrEmpty
        }

        It 'rejects a tenant ID that is no GUID before reading' {
            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Get-GovernanceRequest -Kind Master -GoverningTenantId $script:MasterId -GovernedTenantId "x' or 1 eq 1"
                }
            } | Should -Throw -ExpectedMessage '*Ungültige Tenant-ID*'

            Should -Invoke Get-GraphCollection -Times 0 -Exactly
        }
    }

    Context 'ConvertTo-GovernanceRequestObject' {
        It 'reads the template, the version as a number and the counts from the snapshot' {
            $request = ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r1' -PolicyId 't0' -Version '4' -Roles 2 -Applications 1)

            $request.Id | Should -Be 'r1'
            $request.PolicyId | Should -Be 't0'
            $request.Version | Should -Be 4
            $request.Status | Should -Be 'pending'
            $request.RoleCount | Should -Be 2
            $request.ApplicationCount | Should -Be 1
            $request.ExpirationUtc | Should -BeGreaterThan ([datetime]::UtcNow)
        }

        It 'does not stumble over a request without a snapshot' {
            $request = ConvertTo-GovernanceRequestObject -Item ([pscustomobject]@{ id = 'r1'; status = 'pending' })

            $request.PolicyId | Should -BeNullOrEmpty
            $request.Version | Should -BeNullOrEmpty
            $request.RoleCount | Should -Be 0
            $request.ApplicationCount | Should -Be 0
        }
    }

    Context 'Test-GovernanceRequestRefusal' {
        It 'recognizes HTTP <Status> with the text <Text> as a refusal: <Expected>' -ForEach @(
            @{ Status = 409; Text = 'Conflict'; Expected = $true }
            @{ Status = 400; Text = 'A governance relationship for this policy template already exists.'; Expected = $true }
            @{ Status = 400; Text = 'An active relationship with this template exists.'; Expected = $true }
            @{ Status = 400; Text = 'Duplicate request.'; Expected = $true }
            @{ Status = 400; Text = 'Es besteht bereits eine aktive Beziehung.'; Expected = $true }
            @{ Status = 400; Text = 'The governancePolicyTemplateOdata field is required.'; Expected = $false }
            @{ Status = 403; Text = 'Insufficient privileges'; Expected = $false }
            @{ Status = 404; Text = 'The policy template was not found.'; Expected = $false }
            @{ Status = 500; Text = 'Internal server error'; Expected = $false }
        ) {
            $record = New-TestGraphError -StatusCode $Status -Code 'Error' -Message $Text

            Test-GovernanceRequestRefusal -ErrorRecord $record | Should -Be $Expected
        }
    }

    Context 'New-GovernanceRequest' {
        BeforeEach {
            Mock Invoke-Graph {
                $script:Posts.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $Body })

                if ($script:PostOutcome.Count -gt 0) {
                    $outcome = $script:PostOutcome[0]
                    $script:PostOutcome = @($script:PostOutcome | Select-Object -Skip 1)

                    if ($outcome -is [System.Management.Automation.ErrorRecord]) {
                        throw $outcome
                    }

                    return $outcome
                }

                return New-RawRequest -Id 'req-1' -PolicyId 't0' -Version 3
            }
            $script:PostOutcome = @()
        }

        It 'posts the governed tenant and the full v1.0 template URL and returns the request' {
            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Refused | Should -BeFalse
            $result.Api | Should -Be 'v1.0'
            $result.Request.Id | Should -Be 'req-1'
            $result.Request.PolicyId | Should -Be 't0'
            $script:Posts.Count | Should -Be 1
            $script:Posts[0].Method | Should -Be 'POST'
            $script:Posts[0].Uri | Should -Be $script:RequestsEndpoint
            @($script:Posts[0].Body.Keys) | Should -Be @('governedTenantId', 'tenantGovernancePolicyTemplate@odata.bind')
            $script:Posts[0].Body['governedTenantId'] | Should -Be $script:MemberId
            $script:Posts[0].Body['tenantGovernancePolicyTemplate@odata.bind'] |
                Should -Be 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates/t0'
        }

        It 'falls back once to beta with the beta key and the beta URL when v1.0 fails, and logs the fallback' {
            $script:PostOutcome = @((New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'The governancePolicyTemplateOdata field is required.'))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Api | Should -Be 'beta'
            $result.Request.Id | Should -Be 'req-1'
            $script:Posts.Count | Should -Be 2
            $script:Posts[0].Uri | Should -Be $script:RequestsEndpoint
            $script:Posts[1].Uri | Should -Be 'https://graph.microsoft.com/beta/directory/tenantGovernance/governanceRequests'
            @($script:Posts[1].Body.Keys) | Should -Be @('governedTenantId', 'governancePolicyTemplate@odata.bind')
            $script:Posts[1].Body['governancePolicyTemplate@odata.bind'] |
                Should -Be 'https://graph.microsoft.com/beta/directory/tenantGovernance/governancePolicyTemplates/t0'
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*mit v1.0 fehlgeschlagen*governancePolicyTemplateOdata*Rückfall auf beta*' }).Count | Should -Be 1
        }

        It 'shows the fallback to beta once per run on the console and keeps the answer of v1.0 in a detail line for the log file' {
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message; Symbol = $Symbol; Detail = [bool] $Detail }) }
            $script:BetaNoticeShown = $false
            $script:PostOutcome = @(
                (New-TestGraphError -StatusCode 400 -Code 'Invalid bind property name' -Message 'Invalid bind property name tenantGovernancePolicyTemplate')
                (New-RawRequest -Id 'r1' -PolicyId 't0' -Version 3)
                (New-TestGraphError -StatusCode 400 -Code 'Invalid bind property name' -Message 'Invalid bind property name tenantGovernancePolicyTemplate')
                (New-RawRequest -Id 'r2' -PolicyId 't0' -Version 3)
            )

            $null = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $script:Posts.Count | Should -Be 4
            $visible = @($script:Logged | Where-Object { -not $_.Detail })
            @($visible | Where-Object { $_.Message -like 'Request über beta angelegt*' }).Count | Should -Be 1
            @($visible | Where-Object { $_.Message -like 'Request über beta angelegt*' })[0].Symbol | Should -Be 'Info'
            @($visible | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Detail -and $_.Level -eq 'WARN' -and $_.Message -like '*mit v1.0 fehlgeschlagen*Invalid bind property name*Rückfall auf beta*' }).Count | Should -Be 2
            @($script:Logged | Where-Object { $_.Detail -and $_.Message -eq 'Der Request für das Template t0 wurde über beta angelegt.' }).Count | Should -Be 2
            $script:BetaNoticeShown | Should -BeTrue
        }

        It 'shows the line about beta again in the next run' {
            Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message; Symbol = $Symbol; Detail = [bool] $Detail }) }
            $script:BetaNoticeShown = $true
            $script:PostOutcome = @((New-TestGraphError -StatusCode 400 -Code 'Error' -Message 'v1.0 does not know this request'))

            $null = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            @($script:Logged | Where-Object { -not $_.Detail -and $_.Message -like 'Request über beta angelegt*' }).Count | Should -Be 0

            $script:BetaNoticeShown = $false
            $script:PostOutcome = @((New-TestGraphError -StatusCode 400 -Code 'Error' -Message 'v1.0 does not know this request'))

            $null = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            @($script:Logged | Where-Object { -not $_.Detail -and $_.Message -like 'Request über beta angelegt*' }).Count | Should -Be 1
        }

        It 'falls back on HTTP <Status> as well' -ForEach @(
            @{ Status = 400 }
            @{ Status = 404 }
            @{ Status = 415 }
        ) {
            $script:PostOutcome = @((New-TestGraphError -StatusCode $Status -Code 'Error' -Message 'v1.0 does not know this request'))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Api | Should -Be 'beta'
            $script:Posts.Count | Should -Be 2
        }

        It 'does not fall back on HTTP <Status> and passes the error on after one call' -ForEach @(
            @{ Status = 401 }
            @{ Status = 403 }
            @{ Status = 429 }
        ) {
            $script:PostOutcome = @((New-TestGraphError -StatusCode $Status -Code 'Error' -Message 'not because of the version'))

            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
                }
            } | Should -Throw -ExpectedMessage "*$Status*"

            $script:Posts.Count | Should -Be 1
        }

        It 'does not fall back when there was no HTTP answer, because it is unclear whether the request exists' {
            $script:PostOutcome = @([System.Management.Automation.ErrorRecord]::new(
                    [System.InvalidOperationException]::new('Microsoft Graph war nicht erreichbar'), 'NoAnswer', 'NotSpecified', $null))

            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
                }
            } | Should -Throw -ExpectedMessage '*nicht erreichbar*'

            $script:Posts.Count | Should -Be 1
        }

        It 'reports a refusal because of an existing relationship as Refused and does not fall back' {
            $script:PostOutcome = @((New-TestGraphError -StatusCode 409 -Code 'Conflict' -Message 'A governance relationship for this policy template already exists.'))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Refused | Should -BeTrue
            $result.Request | Should -BeNullOrEmpty
            $result.Message | Should -BeLike '*already exists*'
            $script:Posts.Count | Should -Be 1
        }

        It 'reports a refusal by beta as Refused too' {
            $script:PostOutcome = @(
                (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'The governancePolicyTemplateOdata field is required.')
                (New-TestGraphError -StatusCode 409 -Code 'Conflict' -Message 'already exists')
            )

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Refused | Should -BeTrue
            $result.Api | Should -Be 'beta'
            $script:Posts.Count | Should -Be 2
        }

        It 'fails with both messages when v1.0 and beta fail' {
            $script:PostOutcome = @(
                (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'v1.0 rejects the request')
                (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'beta rejects the request too')
            )

            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
                }
            } | Should -Throw -ExpectedMessage '*weder mit v1.0 noch mit beta*v1.0 rejects the request*beta rejects the request too*'

            $script:Posts.Count | Should -Be 2
        }

        It 'sends no second request after a server error of v1.0 when that request exists' {
            $script:PostOutcome = @((New-TestGraphError -StatusCode 502 -Code 'BadGateway' -Message 'Bad gateway'))
            Mock Get-GovernanceRequest { ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'req-9' -PolicyId 't0' -Version 3) }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Request.Id | Should -Be 'req-9'
            $result.Api | Should -Be 'v1.0'
            $script:Posts.Count | Should -Be 1
            Should -Invoke Get-GovernanceRequest -Times 1 -Exactly -ParameterFilter {
                $Kind -eq 'Master' -and $GoverningTenantId -eq $script:MasterId -and $GovernedTenantId -eq $script:MemberId -and $PendingOnly
            }
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Serverfehler*req-9*kein zweiter*' }).Count | Should -Be 1
        }

        It 'falls back to beta after a server error of v1.0 when no such request exists' {
            $script:PostOutcome = @((New-TestGraphError -StatusCode 500 -Code 'InternalServerError' -Message 'Internal server error'))
            Mock Get-GovernanceRequest { ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'req-9' -PolicyId 'another-template') }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            }

            $result.Api | Should -Be 'beta'
            $script:Posts.Count | Should -Be 2
        }

        It 'does not look for an existing request after a client error of v1.0' {
            $script:PostOutcome = @((New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'Bad request'))
            Mock Get-GovernanceRequest {}

            Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
            } | Out-Null

            Should -Invoke Get-GovernanceRequest -Times 0 -Exactly
        }

        It 'stops when the answer carries no ID or no body at all and does not try beta, because the request may exist: <Case>' -ForEach @(
            @{ Case = 'no ID'; Answer = [pscustomobject]@{ status = 'pending' } }
            @{ Case = 'no body'; Answer = $null }
        ) {
            $script:PostOutcome = @($Answer)

            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
                }
            } | Should -Throw -ExpectedMessage '*keine ID*unklar*'

            $script:Posts.Count | Should -Be 1
        }

        It 'rejects an unsafe template ID and a tenant ID that is no GUID before sending anything' {
            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 'x/../y' } } |
                Should -Throw -ExpectedMessage '*Ungültige Template-ID*'
            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { New-GovernanceRequest -GovernedTenantId 'nope' -TemplateId 't0' } } |
                Should -Throw -ExpectedMessage '*Ungültige Tenant-ID*'

            $script:Posts.Count | Should -Be 0
        }

        It 'sends a token-free log and a token-free error when Graph echoes a token' {
            $token = New-SignInToken
            $script:PostOutcome = @(
                (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message "Anfrage mit Bearer $token abgelehnt")
                (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message "beta mit Bearer $token abgelehnt")
            )
            $failure = $null

            try {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    New-GovernanceRequest -GovernedTenantId $script:MemberId -TemplateId 't0'
                }
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -Not -BeNullOrEmpty
            $failure | Should -Not -Match 'eyJ'
            $failure | Should -Not -Match ([regex]::Escape($token))
        }
    }

    Context 'Approve-GovernanceRequest' {
        BeforeEach {
            $script:MemberSession.Account = 'admin@member.example.com'
            $script:MemberSession.RoleName = $script:TgaName
            $script:MemberSession.RoleDefinitionId = $script:TgaId
            $script:MemberSession.RoleReady = $true
            $script:MemberSession.Claims = [pscustomobject]@{
                TenantId          = $script:MemberId
                HomeTenantId      = $script:MemberId
                Account           = 'admin@member.example.com'
                PreferredUsername = 'admin@member.example.com'
                ObjectId          = '00000000-0000-0000-0000-0000000000aa'
                ClientAppId       = $script:GraphCliClientId
                Scopes            = @('TenantGovernance-Invitation.ReadWrite.All', 'TenantGovernance-Request.ReadWrite.All')
                Wids              = @($script:TgaId)
                IssuedAt          = [datetime]::UtcNow.AddMinutes(-5)
                Expires           = [datetime]::UtcNow.AddMinutes(55)
            }
            Mock Invoke-Graph {
                $script:Posts.Add([pscustomobject]@{
                        Method        = $Method
                        Uri           = $Uri
                        Headers       = $Headers
                        Body          = $Body
                        TokenTenantId = [string] $script:ActiveSession.Claims.TenantId
                        TokenWids     = @($script:ActiveSession.Claims.Wids)
                    })

                [pscustomobject]@{ id = 'r1'; status = 'pending' }
            }
        }

        It 'sends a PATCH with status accepted to the request and answers Accepted' {
            $outcome = Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com: Template T' -Confirm:$false
            }

            $outcome | Should -Be 'Accepted'
            $script:Posts.Count | Should -Be 1
            $script:Posts[0].Method | Should -Be 'PATCH'
            $script:Posts[0].Uri | Should -Be ($script:RequestsEndpoint + '/r1')
            $script:Posts[0].Headers['Content-Type'] | Should -BeExactly 'application/json'
            @($script:Posts[0].Body.Keys) | Should -Be @('status')
            $script:Posts[0].Body['status'] | Should -Be 'accepted'
            $script:Posts[0].TokenTenantId | Should -BeExactly $script:MemberId
            $script:Posts[0].TokenWids | Should -Contain $script:TgaId
        }

        It 'requires the refreshed native Member token with Tenant Governance Administrator for acceptance' {
            $metadata = Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                Assert-GovernanceRequestAcceptanceSession -Session $script:MemberSession
            }

            $metadata.SessionName | Should -BeExactly "Member::$script:MemberId"
            $metadata.TenantId | Should -BeExactly $script:MemberId
            $metadata.Account | Should -BeExactly 'admin@member.example.com'
            $metadata.ObjectId | Should -Not -BeNullOrEmpty
            $metadata.ClientAppId | Should -Not -BeNullOrEmpty
            $metadata.Wids | Should -Contain $script:TgaId
            $metadata.Wids | Should -Not -Contain $script:RaId
            $metadata.Scopes | Should -Contain 'TenantGovernance-Request.ReadWrite.All'
        }

        It 'does not replace the acceptance role with Tenant Governance Relationship Administrator' -ForEach @(
            @{ MissingScope = $false; WrongRole = $true }
            @{ MissingScope = $true; WrongRole = $false }
        ) {
            if ($WrongRole) {
                $script:MemberSession.RoleName = $script:RaName
                $script:MemberSession.RoleDefinitionId = $script:RaId
                $script:MemberSession.Claims.Wids = @($script:RaId)
            }

            if ($MissingScope) {
                $script:MemberSession.Claims.Scopes = @('TenantGovernance-Invitation.ReadWrite.All')
            }

            {
                Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com: Template T' -Confirm:$false
                }
            } | Should -Throw

            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'preserves complete safe context for 403 and 500 acceptance failures' -ForEach @(
            @{ Status = 403; Code = 'Authorization_RequestDenied'; Message = 'Insufficient directory role' }
            @{ Status = 500; Code = 'InternalServerError'; Message = 'Server response' }
        ) {
            $graphError = New-TestGraphError -StatusCode $Status -Code $Code -Message $Message
            $graphError.Exception.Data['ClientRequestId'] = 'client-request-42'
            $graphError.Exception.Data['request-id'] = 'graph-request-42'
            Mock Invoke-Graph { throw $graphError }

            $caught = $null

            try {
                Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com: Template T' -Confirm:$false
                }
            }
            catch {
                $caught = $_
            }

            [object]::ReferenceEquals($caught.Exception, $graphError.Exception) | Should -BeTrue
            $caught.Exception.Data['GovernanceOperation'] | Should -BeExactly 'Governance-Request-Annahme'
            $caught.Exception.Data['GovernanceRequestId'] | Should -BeExactly 'r1'
            $caught.Exception.Data['MemberTenantId'] | Should -BeExactly $script:MemberId
            $caught.Exception.Data['GovernanceTokenMetadata'].TenantId | Should -BeExactly $script:MemberId
            $caught.Exception.Data['GovernanceTokenMetadata'].IssuedAt | Should -Not -BeNullOrEmpty
            $caught.Exception.Data['GovernanceTokenMetadata'].Expires | Should -Not -BeNullOrEmpty
            $caught.Exception.Data['GovernanceTokenMetadata'].Scopes | Should -Contain 'TenantGovernance-Request.ReadWrite.All'
            ($caught.Exception.Data['GovernanceTokenMetadata'] | ConvertTo-Json -Compress) | Should -Not -Match 'AccessToken|Authorization'

            $diagnostic = New-GovernanceDiagnosticRecord -ErrorRecord $caught -Operation 'Governance-Request-Annahme' -BusinessStep 'Pending Request im Member annehmen' -Tenant 'member.example.com'
            $diagnostic.HttpStatusCode | Should -Be $Status
            $diagnostic.GraphErrorCode | Should -BeExactly $Code
            $diagnostic.GraphMessage | Should -Match $Message
            $diagnostic.GovernanceRequestId | Should -BeExactly 'r1'
            $diagnostic.CorrelationId | Should -BeExactly 'client-request-42'
            $diagnostic.RequestId | Should -BeExactly 'graph-request-42'
        }

        It 'sends nothing under -WhatIf and answers Declined' {
            $outcome = Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com: Template T' -WhatIf
            }

            $outcome | Should -Be 'Declined'
            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'asks with ConfirmImpact High and supports ShouldProcess' {
            $binding = (Get-Command -Name Approve-GovernanceRequest).ScriptBlock.Attributes |
                Where-Object { $_ -is [System.Management.Automation.CmdletBindingAttribute] }

            $binding.SupportsShouldProcess | Should -BeTrue
            $binding.ConfirmImpact | Should -Be 'High'
            (Get-Command -Name Approve-GovernanceRequest).Parameters.ContainsKey('Confirm') | Should -BeTrue
        }

        It 'rejects a request ID that could change the path' {
            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Approve-GovernanceRequest -RequestId '../relationships/x' -Target 't' -Confirm:$false } } |
                Should -Throw -ExpectedMessage '*Ungültige Request-ID*'

            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'asks before every acceptance in a plain run: in a non-interactive host the question fails and nothing is sent' {
            $probe = @'
param($ScriptPath)
. $ScriptPath -GoverningTenantFqdn 'governing.example.com'
$global:Sent = [System.Collections.Generic.List[string]]::new()
function Invoke-Graph { param($Method, $Uri, $Body) $global:Sent.Add("$Method $Uri") }
$script:ActiveSession = [pscustomobject]@{
    Kind = 'Member'
    TenantFqdn = 'member.example.com'
    TenantId = '00000000-0000-0000-0000-000000000002'
    Account = 'admin@member.example.com'
    RoleName = 'Tenant Governance Administrator'
    RoleDefinitionId = 'aaaaaaaa-0000-4000-8000-000000000001'
    RoleReady = $true
    SessionName = 'Member:member.example.com'
    Claims = [pscustomobject]@{
        TenantId = '00000000-0000-0000-0000-000000000002'
        Account = 'admin@member.example.com'
        PreferredUsername = 'admin@member.example.com'
        ObjectId = '00000000-0000-0000-0000-0000000000aa'
        ClientAppId = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        Scopes = @('TenantGovernance-Request.ReadWrite.All')
        Wids = @('aaaaaaaa-0000-4000-8000-000000000001')
        IssuedAt = [datetime]::UtcNow.AddMinutes(-5)
        Expires = [datetime]::UtcNow.AddMinutes(55)
    }
}

$plain = 'ASKED'
try { $null = Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com: Template T'; $plain = 'NOT-ASKED' } catch { $plain = 'ASKED' }
"PLAIN=$plain SENT=$($global:Sent.Count)"

$null = Approve-GovernanceRequest -RequestId 'r1' -Target 'member.example.com: Template T' -Confirm:$false
"CONFIRM-FALSE SENT=$($global:Sent.Count)"
'@
            $probePath = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('probe-' + [guid]::NewGuid().ToString('N') + '.ps1')
            [System.IO.File]::WriteAllText($probePath, $probe, [System.Text.UTF8Encoding]::new($false))

            try {
                $lines = @(& pwsh -NoProfile -NonInteractive -File $probePath -ScriptPath $script:HandshakePath 2>&1 | ForEach-Object { [string] $_ })
            }
            finally {
                Remove-Item -LiteralPath $probePath -Force -ErrorAction SilentlyContinue
            }

            $lines | Should -Contain 'PLAIN=ASKED SENT=0'
            $lines | Should -Contain 'CONFIRM-FALSE SENT=1'
        }
    }

    Context 'Find-ActiveRelationship' {
        It 'finds the active relationship to the template and takes the version into account only when asked' {
            $relationships = @(
                New-RawRelationship -Id 'a' -PolicyId 't0' -Version 2
                New-RawRelationship -Id 'b' -PolicyId 't0' -Version 3
            )

            (Find-ActiveRelationship -Relationship $relationships -PolicyId 't0').id | Should -Be 'a'
            (Find-ActiveRelationship -Relationship $relationships -PolicyId 't0' -ExpectedVersion 3).id | Should -Be 'b'
            (Find-ActiveRelationship -Relationship $relationships -PolicyId 't0' -ExpectedVersion '3').id | Should -Be 'b'
            Find-ActiveRelationship -Relationship $relationships -PolicyId 't0' -ExpectedVersion 4 | Should -BeNullOrEmpty
            Find-ActiveRelationship -Relationship $relationships -PolicyId 't1' | Should -BeNullOrEmpty
        }

        It 'ignores relationships that are not active, were added by addOnTenant or belong to default, and compares IDs without regard to case' {
            $relationships = @(
                New-RawRelationship -Id 'terminated' -PolicyId 't0' -Status 'terminated'
                New-RawRelationship -Id 'addon' -PolicyId 't0' -CreatedType 'addOnTenant'
                New-RawRelationship -Id 'default' -PolicyId 'default'
                New-RawRelationship -Id 'upper' -PolicyId 'T0' -Version 3
            )

            (Find-ActiveRelationship -Relationship $relationships -PolicyId 't0').id | Should -Be 'upper'
            Find-ActiveRelationship -Relationship $relationships -PolicyId 'default' | Should -BeNullOrEmpty
        }

        It 'does not match a relationship whose version cannot be read when a version is expected' {
            $relationships = @(New-RawRelationship -PolicyId 't0' -Version $null)

            Find-ActiveRelationship -Relationship $relationships -PolicyId 't0' -ExpectedVersion 3 | Should -BeNullOrEmpty
            Find-ActiveRelationship -Relationship $relationships -PolicyId 't0' | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'Wait-GovernanceCondition' {
    BeforeEach {
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        $script:Checks = 0
        Mock Write-Log {}
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
    }

    It 'returns at once without waiting when the condition is already met' {
        $result = Wait-GovernanceCondition -Description 'Test' -TimeoutSeconds 60 -Condition { $script:Checks++; $true }

        $result.Met | Should -BeTrue
        $result.Attempts | Should -Be 1
        $result.WaitedSeconds | Should -Be 0
        $script:Sleeps.Count | Should -Be 0
    }

    It 'waits 2, 4, 8, 16 and then 30 seconds until the condition is met' {
        $result = Wait-GovernanceCondition -Description 'Test' -TimeoutSeconds 600 -Condition { $script:Checks++; $script:Checks -gt 6 }

        $result.Met | Should -BeTrue
        $result.Attempts | Should -Be 7
        $script:Sleeps | Should -Be @(2, 4, 8, 16, 30, 30)
        $result.WaitedSeconds | Should -Be 90
    }

    It 'gives up after the timeout with Met false, having waited exactly the timeout' {
        $result = Wait-GovernanceCondition -Description 'Test' -TimeoutSeconds 60 -Condition { $script:Checks++; $false }

        $result.Met | Should -BeFalse
        $result.Attempts | Should -Be 6
        $script:Sleeps | Should -Be @(2, 4, 8, 16, 30)
    }

    It 'shortens the last wait to the time that is left' {
        $result = Wait-GovernanceCondition -Description 'Test' -TimeoutSeconds 35 -Condition { $false }

        $result.Met | Should -BeFalse
        $script:Sleeps | Should -Be @(2, 4, 8, 16, 5)
    }

    It 'checks exactly once and never sleeps with a timeout of 0' {
        $result = Wait-GovernanceCondition -Description 'Test' -TimeoutSeconds 0 -Condition { $script:Checks++; $false }

        $result.Met | Should -BeFalse
        $result.Attempts | Should -Be 1
        $script:Checks | Should -Be 1
        $script:Sleeps.Count | Should -Be 0
    }

    It 'passes an error of the condition on at once' {
        { Wait-GovernanceCondition -Description 'Test' -TimeoutSeconds 60 -Condition { throw 'Lesefehler' } } | Should -Throw -ExpectedMessage '*Lesefehler*'

        $script:Sleeps.Count | Should -Be 0
    }

    It 'names what it waits for before each wait' {
        $script:Logged = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log { $script:Logged.Add($Message) }

        $null = Wait-GovernanceCondition -Description 'Die Beziehungen sind noch nicht aktiv' -TimeoutSeconds 6 -Condition { $false }

        $script:Logged | Should -Be @(
            'Die Beziehungen sind noch nicht aktiv. Versuch 1, erneuter Versuch in 2 Sekunden.'
            'Die Beziehungen sind noch nicht aktiv. Versuch 2, erneuter Versuch in 4 Sekunden.'
        )
    }
}

Describe 'Phase 2 steps' {
    BeforeAll {
        function Invoke-MemberAcceptance {
            param(
                [object[]] $Sent,

                [int] $TimeoutSeconds = 600
            )

            return Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                Invoke-RequestAcceptance -Sent $Sent -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com' -TimeoutSeconds $TimeoutSeconds
            }
        }
        function New-Work {
            param([string] $Name = 'Bnk-Tier0-01', [string] $Id = 't0', [string] $Kind = 'Missing', [object] $Version = 3)

            return [pscustomobject]@{
                Template     = New-ManagedTemplate -Name $Name -Id $Id -Version $Version
                Kind         = $Kind
                Relationship = $null
            }
        }

        function New-Sent {
            param([string] $Name = 'Bnk-Tier0-01', [string] $Id = 't0', [string] $RequestId = 'r0', [string] $Kind = 'Missing', [object] $Version = 3)

            return [pscustomobject]@{
                Template  = New-ManagedTemplate -Name $Name -Id $Id -Version $Version
                Kind      = $Kind
                RequestId = $RequestId
                Request   = ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id $RequestId -PolicyId $Id -Version $Version)
                Api       = 'v1.0'
            }
        }

        function New-Accepted {
            param([string] $Name = 'Bnk-Tier0-01', [string] $Id = 't0', [string] $RequestId = 'r0', [string] $Kind = 'Missing', [object] $Version = 3)

            return [pscustomobject]@{
                Template        = New-ManagedTemplate -Name $Name -Id $Id -Version $Version
                Kind            = $Kind
                RequestId       = $RequestId
                ExpectedVersion = $Version
            }
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Sleeps = [System.Collections.Generic.List[int]]::new()
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:Order = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log {
            $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message })
            $script:Order.Add("LOG $Message")
        }
        Mock Start-Sleep { $script:Sleeps.Add([int] $Seconds) }
        Mock Invoke-Graph {}
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    Context 'Invoke-RequestCreation' {
        BeforeEach {
            Mock New-GovernanceRequest {
                $script:Order.Add("NEW $TemplateId")

                if ($script:CreationOutcome.ContainsKey($TemplateId)) {
                    $outcome = $script:CreationOutcome[$TemplateId]

                    if ($outcome -is [System.Management.Automation.ErrorRecord]) {
                        throw $outcome
                    }

                    return $outcome
                }

                [pscustomobject]@{
                    Refused = $false
                    Request = ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id "req-$TemplateId" -PolicyId $TemplateId)
                    Api     = 'v1.0'
                    Message = ''
                }
            }
            Mock Get-GovernanceRelationship { @($script:Relationships) }
            $script:CreationOutcome = @{}
            $script:Relationships = @()
        }

        It 'creates one request per work item in the order given and hands back the requests' {
            $work = @((New-Work -Name 'Bnk-Tier0-01' -Id 't0'), (New-Work -Name 'Bnk-Tier1-01' -Id 't1' -Kind 'Stale'))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work $work -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Sent.RequestId | Should -Be @('req-t0', 'req-t1')
            $result.Sent.Kind | Should -Be @('Missing', 'Stale')
            $result.Sent.Template.Id | Should -Be @('t0', 't1')
            $result.Current | Should -Be 0
            $result.FailedCount | Should -Be 0
            @($result.Problems).Count | Should -Be 0
            Should -Invoke New-GovernanceRequest -Times 2 -Exactly -ParameterFilter { $GovernedTenantId -eq $script:MemberId }
            @($script:Order | Where-Object { $_ -like 'NEW *' }) | Should -Be @('NEW t0', 'NEW t1')
        }

        It 'stops at the first failure, keeps the requests created before it and names the templates it did not process' {
            $script:CreationOutcome['t1'] = New-TestGraphError -StatusCode 500 -Code 'Error' -Message 'Serverfehler'
            $work = @((New-Work -Id 't0'), (New-Work -Name 'Bnk-Tier1-01' -Id 't1'), (New-Work -Name 'Bnk-Tier2-01' -Id 't2'))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work $work -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Sent.RequestId | Should -Be @('req-t0')
            $result.FailedCount | Should -Be 2
            @($result.Problems).Count | Should -Be 2
            $result.Problems[0] | Should -BeLike "*'Bnk-Tier1-01' konnte nicht angelegt werden*Serverfehler*"
            $result.Problems[1] | Should -Be 'Die übrigen 1 Template(s) wurden nicht bearbeitet.'
            Should -Invoke New-GovernanceRequest -Times 2 -Exactly
        }

        It 'treats the refusal of a Missing template as Current when an active relationship exists, without a warning' {
            $script:CreationOutcome['t0'] = [pscustomobject]@{ Refused = $true; Request = $null; Api = 'v1.0'; Message = 'already exists' }
            $script:Relationships = @(New-RawRelationship -PolicyId 't0' -Version 3)

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work @((New-Work)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Current | Should -Be 1
            @($result.Sent).Count | Should -Be 0
            @($result.Problems).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
            Should -Invoke Get-GovernanceRelationship -Times 1 -Exactly -ParameterFilter {
                $GovernedTenantId -eq $script:MemberId -and $GoverningTenantId -eq $script:MasterId
            }
        }

        It 'treats the refusal of a Stale template as Current as well, but warns that it cannot be renewed this way' {
            $script:CreationOutcome['t0'] = [pscustomobject]@{ Refused = $true; Request = $null; Api = 'v1.0'; Message = 'already exists' }
            $script:Relationships = @(New-RawRelationship -PolicyId 't0' -Version 2)

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work @((New-Work -Kind 'Stale')) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Current | Should -Be 1
            @($result.Problems).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*'Bnk-Tier0-01' ist veraltet*lehnt den Request ab*Current*nicht möglich*" }).Count | Should -Be 1
        }

        It 'reports a refusal as a problem when no active relationship exists, and stops' {
            $script:CreationOutcome['t0'] = [pscustomobject]@{ Refused = $true; Request = $null; Api = 'v1.0'; Message = 'already exists' }
            $work = @((New-Work -Id 't0'), (New-Work -Name 'Bnk-Tier1-01' -Id 't1'))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work $work -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Current | Should -Be 0
            $result.Problems[0] | Should -BeLike "*'Bnk-Tier0-01' wurde abgelehnt (already exists), aber es besteht keine aktive Beziehung*"
            $result.Problems[1] | Should -Be 'Die übrigen 1 Template(s) wurden nicht bearbeitet.'
            Should -Invoke New-GovernanceRequest -Times 1 -Exactly
        }

        It 'does not take a relationship of another template, an inactive one or one on default for the refusal' {
            $script:CreationOutcome['t0'] = [pscustomobject]@{ Refused = $true; Request = $null; Api = 'v1.0'; Message = 'already exists' }
            $script:Relationships = @(
                New-RawRelationship -PolicyId 't1' -Version 3
                New-RawRelationship -PolicyId 't0' -Version 3 -Status 'terminated'
                New-RawRelationship -PolicyId 'default'
            )

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work @((New-Work)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Current | Should -Be 0
            $result.Problems[0] | Should -BeLike '*keine aktive Beziehung*'
        }

        It 'reports a problem when the relationships cannot be read to check a refusal' {
            $script:CreationOutcome['t0'] = [pscustomobject]@{ Refused = $true; Request = $null; Api = 'v1.0'; Message = 'already exists' }
            Mock Get-GovernanceRelationship { throw (New-TestGraphError -StatusCode 500 -Code 'Error' -Message 'Lesefehler') }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Invoke-RequestCreation -Work @((New-Work)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }

            $result.Problems[0] | Should -BeLike '*wurde abgelehnt*nicht gelesen werden*Lesefehler*'
            $result.Current | Should -Be 0
        }
    }

    Context 'Invoke-RequestAcceptance' {
        BeforeEach {
            $script:OpenRequests = @()
            $script:Reads = 0
            $script:AppearsAtRead = 1
            Mock Get-GovernanceRequest {
                $script:Reads++
                $script:Order.Add('LIST')

                if ($script:Reads -ge $script:AppearsAtRead) {
                    @($script:OpenRequests)
                }
            }
            Mock Approve-GovernanceRequest {
                $script:Order.Add("APPROVE $RequestId")

                if ($script:ApproveOutcome.ContainsKey($RequestId)) {
                    $outcome = $script:ApproveOutcome[$RequestId]

                    if ($outcome -is [System.Management.Automation.ErrorRecord]) {
                        throw $outcome
                    }

                    return $outcome
                }

                'Accepted'
            }
            $script:ApproveOutcome = @{}
        }

        It 'matches each request by ID and policyId, shows the snapshot first and then accepts' {
            $script:OpenRequests = @(
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0' -Version 3 -Roles 2 -Applications 1)
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r1' -PolicyId 't1' -Version 5)
            )
            $sent = @((New-Sent -Id 't0' -RequestId 'r0'), (New-Sent -Name 'Bnk-Tier1-01' -Id 't1' -RequestId 'r1' -Version 5))

            $result = Invoke-MemberAcceptance -Sent $sent

            $result.Accepted.RequestId | Should -Be @('r0', 'r1')
            $result.Accepted.ExpectedVersion | Should -Be @(3, 5)
            $result.Pending | Should -Be 0
            @($result.Skipped).Count | Should -Be 0
            @($result.Failed).Count | Should -Be 0
            @($result.Problems).Count | Should -Be 0
            Should -Invoke Approve-GovernanceRequest -Times 2 -Exactly -ParameterFilter { $Target -like "member.example.com: Template 'Bnk-Tier*" }
            $snapshot = @($script:Order | Where-Object { $_ -like 'LOG Snapshot des Requests r0*' })
            $snapshot.Count | Should -Be 1
            $snapshot[0] | Should -BeLike "*für member.example.com: Template 'Bnk-Tier0-01' (Version 3), Rollenzuweisungen: 2, Anwendungen: 1.*"
            $script:Order.IndexOf($snapshot[0]) | Should -BeLessThan $script:Order.IndexOf('APPROVE r0')
            @($script:Order | Where-Object { $_ -like 'LOG   Rollenzuweisung: Gruppe *: Rolle 1' }).Count | Should -BeGreaterThan 0
            @($script:Order | Where-Object { $_ -like 'LOG   Anwendung: App 1 (*)' }).Count | Should -Be 1
        }

        It 'waits with the backoff 2, 4 until the requests are visible in the Member' {
            $script:AppearsAtRead = 3
            $script:OpenRequests = @(ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0'))

            $result = Invoke-MemberAcceptance -Sent @((New-Sent))

            $result.Accepted.RequestId | Should -Be @('r0')
            $script:Sleeps | Should -Be @(2, 4)
            Should -Invoke Get-GovernanceRequest -Times 3 -Exactly -ParameterFilter {
                $Kind -eq 'Member' -and $GoverningTenantId -eq $script:MasterId -and $GovernedTenantId -eq $script:MemberId -and $PendingOnly
            }
        }

        It 'does not accept a request that is not visible after the timeout and counts it as pending' {
            $script:AppearsAtRead = 1000

            $result = Invoke-MemberAcceptance -Sent @((New-Sent)) -TimeoutSeconds 60

            @($result.Accepted).Count | Should -Be 0
            $result.Pending | Should -Be 1
            $result.Problems[0] | Should -BeLike '*r0*60 Sekunden nicht sichtbar*Propagation-Timeout*bleibt offen*'
            Should -Invoke Approve-GovernanceRequest -Times 0 -Exactly
            $script:Sleeps | Should -Be @(2, 4, 8, 16, 30)
        }

        It 'does not accept a visible request of another ID and accepts only the ones it created' {
            $script:OpenRequests = @(
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'old-request' -PolicyId 't0')
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0')
            )

            $result = Invoke-MemberAcceptance -Sent @((New-Sent))

            $result.Accepted.RequestId | Should -Be @('r0')
            Should -Invoke Approve-GovernanceRequest -Times 1 -Exactly -ParameterFilter { $RequestId -eq 'r0' }
        }

        It 'does not accept a request with the right ID that belongs to another template' {
            $script:OpenRequests = @(ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 'another-template'))

            $result = Invoke-MemberAcceptance -Sent @((New-Sent))

            @($result.Accepted).Count | Should -Be 0
            $result.Pending | Should -Be 1
            $result.Problems[0] | Should -BeLike "*r0*gehört zum Template 'another-template' statt zu 'Bnk-Tier0-01'*nicht angenommen*"
            Should -Invoke Approve-GovernanceRequest -Times 0 -Exactly
        }

        It 'warns when the snapshot has another version than the template and takes the version of the snapshot as the expected one' {
            $script:OpenRequests = @(ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0' -Version 4))

            $result = Invoke-MemberAcceptance -Sent @((New-Sent -Version 3))

            $result.Accepted.ExpectedVersion | Should -Be @(4)
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Snapshot des Requests*'Bnk-Tier0-01' hat die Version 4, das Template*Version 3*" }).Count | Should -Be 1
        }

        It 'expects the version of the template when the snapshot carries none' {
            $script:OpenRequests = @(ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0' -Version $null))

            $result = Invoke-MemberAcceptance -Sent @((New-Sent -Version 3))

            $result.Accepted.ExpectedVersion | Should -Be @(3)
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
        }

        It 'counts a declined acceptance as pending, names it and goes on with the next request' {
            $script:ApproveOutcome['r0'] = 'Declined'
            $script:OpenRequests = @(
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0')
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r1' -PolicyId 't1')
            )

            $result = Invoke-MemberAcceptance -Sent @((New-Sent), (New-Sent -Name 'Bnk-Tier1-01' -Id 't1' -RequestId 'r1'))

            $result.Accepted.RequestId | Should -Be @('r1')
            $result.Pending | Should -Be 1
            $result.Skipped.RequestId | Should -Be @('r0')
            @($result.Failed).Count | Should -Be 0
            @($result.Problems).Count | Should -Be 0
            @($script:Logged | Where-Object {
                    $_.Message -like "*Request r0 für 'Bnk-Tier0-01' wurde nicht bestätigt und bleibt offen.*"
                }).Count | Should -Be 1
            Should -Invoke Approve-GovernanceRequest -Times 2 -Exactly
        }

        It 'stops after [S] and leaves the current and remaining requests pending' {
            $script:ApproveOutcome['r0'] = 'Stopped'
            $script:OpenRequests = @(
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0')
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r1' -PolicyId 't1')
            )

            $result = Invoke-MemberAcceptance -Sent @((New-Sent), (New-Sent -Name 'Bnk-Tier1-01' -Id 't1' -RequestId 'r1'))

            @($result.Accepted).Count | Should -Be 0
            $result.Pending | Should -Be 2
            $result.Skipped.RequestId | Should -Be @('r0')
            @($result.Failed).Count | Should -Be 0
            @($result.Problems).Count | Should -Be 0
            $result.Stopped | Should -BeTrue
            Should -Invoke Approve-GovernanceRequest -Times 1 -Exactly -ParameterFilter { $RequestId -eq 'r0' }
        }

        It 'stops at the first error of an acceptance and counts it and the rest as pending' {
            $script:ApproveOutcome['r1'] = New-TestGraphError -StatusCode 500 -Code 'Error' -Message 'Serverfehler'
            $script:OpenRequests = @(
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r0' -PolicyId 't0')
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r1' -PolicyId 't1')
                ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'r2' -PolicyId 't2')
            )
            $sent = @(
                New-Sent -RequestId 'r0'
                New-Sent -Name 'Bnk-Tier1-01' -Id 't1' -RequestId 'r1'
                New-Sent -Name 'Bnk-Tier2-01' -Id 't2' -RequestId 'r2'
            )

            $result = Invoke-MemberAcceptance -Sent $sent

            $result.Accepted.RequestId | Should -Be @('r0')
            $result.Pending | Should -Be 2
            @($result.Skipped).Count | Should -Be 0
            $result.Failed.RequestId | Should -Be @('r1')
            $result.Problems[0] | Should -BeLike "*'Bnk-Tier1-01' konnte nicht angenommen werden*Serverfehler*2 Request(s) bleiben offen*"
            $script:ApproveOutcome['r1'].Exception.Data['GovernanceRequestId'] | Should -BeExactly 'r1'
            $script:ApproveOutcome['r1'].Exception.Data['MemberTenantId'] | Should -BeExactly $script:MemberId
            $script:ApproveOutcome['r1'].Exception.Data['GovernanceTemplateId'] | Should -BeExactly 't1'
            $script:ApproveOutcome['r1'].Exception.Data['GovernanceTemplateVersion'] | Should -Be '3'
            Should -Invoke Approve-GovernanceRequest -Times 2 -Exactly
        }

        It 'accepts nothing when the open requests cannot be read' {
            Mock Get-GovernanceRequest { throw (New-TestGraphError -StatusCode 500 -Code 'Error' -Message 'Lesefehler') }

            $result = Invoke-MemberAcceptance -Sent @((New-Sent))

            @($result.Accepted).Count | Should -Be 0
            $result.Pending | Should -Be 1
            @($result.Skipped).Count | Should -Be 0
            @($result.Failed).Count | Should -Be 1
            $result.Problems[0] | Should -BeLike '*konnten im Member nicht gelesen werden*Lesefehler*Es wurde nichts angenommen*'
            Should -Invoke Approve-GovernanceRequest -Times 0 -Exactly
        }
    }

    Context 'Confirm-AcceptedRelationship' {
        BeforeEach {
            $script:Relationships = @()
            $script:Reads = 0
            $script:AppearsAtRead = 1
            Mock Get-GovernanceRelationship {
                $script:Reads++

                if ($script:Reads -ge $script:AppearsAtRead) {
                    @($script:Relationships)
                }
            }
        }

        It 'verifies the relationships that are active with the expected policyId and version' {
            $script:Relationships = @(
                New-RawRelationship -PolicyId 't0' -Version 3
                New-RawRelationship -PolicyId 't1' -Version 5
            )
            $accepted = @((New-Accepted -Id 't0' -RequestId 'r0' -Version 3), (New-Accepted -Name 'Bnk-Tier1-01' -Id 't1' -RequestId 'r1' -Version 5))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-AcceptedRelationship -Accepted $accepted -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 60
            }

            $result.Verified.RequestId | Should -Be @('r0', 'r1')
            @($result.Unverified).Count | Should -Be 0
            $script:Sleeps.Count | Should -Be 0
            Should -Invoke Get-GovernanceRelationship -Times 1 -Exactly
        }

        It 'waits with the backoff 2, 4, 8 until the relationship appears and reads the relationships once per round' {
            $script:AppearsAtRead = 4
            $script:Relationships = @(New-RawRelationship -PolicyId 't0' -Version 3)

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-AcceptedRelationship -Accepted @((New-Accepted)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 600
            }

            @($result.Verified).Count | Should -Be 1
            $script:Sleeps | Should -Be @(2, 4, 8)
            Should -Invoke Get-GovernanceRelationship -Times 4 -Exactly
        }

        It 'leaves a relationship unverified that never appears, with the backoff up to the timeout' {
            $script:Relationships = @()

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-AcceptedRelationship -Accepted @((New-Accepted)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 60
            }

            @($result.Verified).Count | Should -Be 0
            $result.Unverified.RequestId | Should -Be @('r0')
            $script:Sleeps | Should -Be @(2, 4, 8, 16, 30)
        }

        It 'does not accept an older version, another template, an inactive relationship or addOnTenant' {
            $script:Relationships = @(
                New-RawRelationship -PolicyId 't0' -Version 2
                New-RawRelationship -PolicyId 't1' -Version 3
                New-RawRelationship -PolicyId 't0' -Version 3 -Status 'terminated'
                New-RawRelationship -PolicyId 't0' -Version 3 -CreatedType 'addOnTenant'
            )

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-AcceptedRelationship -Accepted @((New-Accepted -Version 3)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 0
            }

            @($result.Verified).Count | Should -Be 0
            @($result.Unverified).Count | Should -Be 1
        }

        It 'verifies what is there and leaves the rest unverified' {
            $script:Relationships = @(New-RawRelationship -PolicyId 't1' -Version 5)
            $accepted = @((New-Accepted -Id 't0' -RequestId 'r0' -Version 3), (New-Accepted -Name 'Bnk-Tier1-01' -Id 't1' -RequestId 'r1' -Version 5))

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-AcceptedRelationship -Accepted $accepted -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 0
            }

            $result.Verified.RequestId | Should -Be @('r1')
            $result.Unverified.RequestId | Should -Be @('r0')
        }

        It 'passes a read error on' {
            Mock Get-GovernanceRelationship { throw (New-TestGraphError -StatusCode 500 -Code 'Error' -Message 'Lesefehler') }

            {
                Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                    Confirm-AcceptedRelationship -Accepted @((New-Accepted)) -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 60
                }
            } | Should -Throw -ExpectedMessage '*500*'
        }
    }
}

Describe 'Invoke-MemberPhase2' {
    BeforeAll {
        function Invoke-Phase2 {
            param(
                [Parameter(Mandatory)]
                [object] $Plan,

                [int] $TimeoutSeconds = 600
            )

            return Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                Invoke-MemberPhase2 -MemberSession $script:MemberSession -MasterSession $script:MasterSession -Plan $Plan -TimeoutSeconds $TimeoutSeconds
            }
        }

        function New-Phase2Plan {
            param([object[]] $Template = @())

            return [pscustomobject]@{
                MemberFqdn     = 'member.example.com'
                MemberTenantId = $script:MemberId
                Mode           = 'reconciliation'
                Templates      = $Template
                KnownTemplates = @()
            }
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:Relationships = @()
        $script:OpenRequests = @()
        $script:T0 = New-ManagedTemplate -Name 'Bnk-Tier0-01' -Id 't0' -Version 3
        $script:T1 = New-ManagedTemplate -Name 'Bnk-Tier1-01' -Id 't1' -Version 5
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        Mock Start-Sleep {}
        Mock Invoke-Graph {}
        Mock Assert-SessionLifetime { [pscustomobject]@{ RemainingMinutes = 50; LimitedBy = 'Token'; LimitUtc = [datetime]::UtcNow.AddMinutes(50) } }
        Mock Get-GovernanceRelationship { @($script:Relationships) }
        Mock Get-GovernanceRequest { @($script:OpenRequests) }
        Mock New-GovernanceRequest { throw 'New-GovernanceRequest darf hier nicht aufgerufen werden.' }
        Mock Approve-GovernanceRequest { throw 'Approve-GovernanceRequest darf hier nicht aufgerufen werden.' }
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    It 'does nothing and answers $null when the Member has no managed templates, so that Phase 2 does not apply' {
        $result = Invoke-Phase2 -Plan (New-Phase2Plan)

        $result | Should -BeNullOrEmpty
        Should -Invoke Get-GovernanceRelationship -Times 0 -Exactly
        Should -Invoke Get-GovernanceRequest -Times 0 -Exactly
        $script:Logged.Count | Should -Be 0
    }

    It 'stops without a call when it is not run in the session of the Member' {
        {
            Invoke-MemberPhase2 -MemberSession $script:MemberSession -MasterSession $script:MasterSession -Plan (New-Phase2Plan -Template @($script:T0)) -TimeoutSeconds 60
        } | Should -Throw -ExpectedMessage "*'member.example.com'*Use-GovernanceSession*"

        Should -Invoke Get-GovernanceRelationship -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'reads the relationships and the open requests in the Master, even though it runs in the Member session' {
        $null = Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0))

        Should -Invoke Get-GovernanceRelationship -Times 1 -Exactly -ParameterFilter { $GovernedTenantId -eq $script:MemberId -and $GoverningTenantId -eq $script:MasterId }
        Should -Invoke Get-GovernanceRequest -Times 1 -Exactly -ParameterFilter { $Kind -eq 'Master' -and $PendingOnly }
    }

    It 'needs no lifetime check and sends nothing when every relationship is current' {
        $script:Relationships = @((New-RawRelationship -PolicyId 't0' -Version 3), (New-RawRelationship -PolicyId 't1' -Version 5))

        $result = Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0, $script:T1))

        $result.Status | Should -Be 'Ready'
        $result.Current | Should -Be 2
        $result.Message | Should -Be 'Phase 2 abgeschlossen: Created 0, Renewed 0, Current 2, Pending 0, Orphans 0, Empty 0.'
        Should -Invoke Assert-SessionLifetime -Times 0 -Exactly
        Should -Invoke New-GovernanceRequest -Times 0 -Exactly
    }

    It 'checks both sessions for 5 minutes before the first write and writes nothing when the Master has too little time left' {
        Mock Assert-SessionLifetime { throw 'Die Restlaufzeit für den Master beträgt nur 2 Minuten.' } -ParameterFilter { $Session.Kind -eq 'Master' }
        $script:Relationships = @((New-RawRelationship -PolicyId 't1' -Version 5))
        $script:Relationships += (New-RawRelationship -PolicyId 'deleted-template' -Version 1)

        $result = Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0, $script:T1))

        $result.Status | Should -Be 'Failed'
        $result.Message | Should -BeLike 'Phase 2 unvollständig: Die Restlaufzeit für den Master beträgt nur 2 Minuten. Es wurde kein Request angelegt. (Created 0, Renewed 0, Current 1, Pending 0, Orphans 1, Empty 0, Terminated 0, TerminationFailed 0, TerminationSkipped 1)'
        Should -Invoke Assert-SessionLifetime -Times 2 -Exactly -ParameterFilter { $MinimumMinutes -eq 5 }
        Should -Invoke New-GovernanceRequest -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'under -WhatIf names every request it would send, sends nothing and plans the Member' {
        $result = & {
            $WhatIfPreference = $true
            Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0, $script:T1))
        }

        $result.Status | Should -Be 'Planned'
        $result.Message | Should -BeLike 'WhatIf (Phase 2): 2 Request(s) würden angelegt und angenommen; es wurde nichts gesendet (Created 0, *'
        Should -Invoke New-GovernanceRequest -Times 0 -Exactly
        Should -Invoke Approve-GovernanceRequest -Times 0 -Exactly
        Should -Invoke Assert-SessionLifetime -Times 0 -Exactly
        $post = "WhatIf:   POST $($script:RequestsEndpoint) mit governedTenantId $($script:MemberId) und tenantGovernancePolicyTemplate@odata.bind $($script:PolicyTemplatesEndpoint)/t0 (Template 'Bnk-Tier0-01', Version 3, Missing)."
        @($script:Logged | Where-Object { $_.Message -eq $post }).Count | Should -Be 1
        @($script:Logged | Where-Object { $_.Message -like "WhatIf:   POST * (Template 'Bnk-Tier1-01', Version 5, Missing)." }).Count | Should -Be 1
        @($script:Logged | Where-Object { $_.Message -like 'WhatIf:   Danach würde jeder Request im Member angenommen*' }).Count | Should -Be 1
    }

    It 'under -WhatIf has nothing to send for a Member whose relationships are current and keeps it Ready' {
        $script:Relationships = @((New-RawRelationship -PolicyId 't0' -Version 3))

        $result = & {
            $WhatIfPreference = $true
            Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0))
        }

        $result.Status | Should -Be 'Ready'
        $result.Message | Should -BeLike 'Phase 2 (WhatIf): Es ist nichts zu senden (Created 0, *'
    }

    It 'plans acceptance of an existing pending request under -WhatIf without recreating it' {
        $script:OpenRequests = @(ConvertTo-GovernanceRequestObject -Item (New-RawRequest -Id 'pending-1' -PolicyId 't0'))

        $result = & {
            $WhatIfPreference = $true
            Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0))
        }

        $result.Status | Should -Be 'Planned'
        $result.Pending | Should -Be 1
        $result.Message | Should -BeLike 'WhatIf (Phase 2): 0 neue und 1 bestehende Request(s)*'
        Should -Invoke New-GovernanceRequest -Times 0 -Exactly
        Should -Invoke Approve-GovernanceRequest -Times 0 -Exactly
    }

    It 'passes a read error of the Master on with the hint for a missing permission, before anything is sent' {
        Mock Get-GovernanceRelationship { throw (New-TestGraphError -StatusCode 403) }

        { Invoke-Phase2 -Plan (New-Phase2Plan -Template @($script:T0)) } |
            Should -Throw -ExpectedMessage '*konnten im Master nicht gelesen werden*HTTP 403*'

        Should -Invoke New-GovernanceRequest -Times 0 -Exactly
    }

    It 'runs Phase 2 once inside Invoke-MemberPhase1 and takes over its status, its message and its counts' {
        Mock Invoke-MemberPhase2 {
            [pscustomobject]@{ Status = 'Failed'; Message = 'Phase 2 unvollständig: Test'; Created = 1; Renewed = 2; Current = 3; Pending = 4; Orphans = 5; Empty = 6 }
        }
        Mock Connect-GovernanceTenant {}
        Mock Initialize-GovernanceRole {}
        $script:MemberSession.RoleSkippedByWhatIf = $false
        $plan = [pscustomobject]@{ MemberFqdn = 'member.example.com'; MemberTenantId = $script:MemberId; Mode = 'reconciliation'; Error = $null; Templates = @($script:T0) }

        $outcome = Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
            Invoke-MemberPhase1 -MemberSession $script:MemberSession -MasterSession $script:MasterSession -Plan $plan -TimeoutSeconds 60
        }

        $outcome.Status | Should -Be 'Failed'
        $outcome.Message | Should -Be 'Phase 2 unvollständig: Test'
        $outcome.Phase2.Created | Should -Be 1
        Should -Invoke Invoke-MemberPhase2 -Times 1 -Exactly
    }
}

Describe 'Termination of orphaned and empty relationships' {
    BeforeAll {
        function New-ScanPlan {
            param(
                [object[]] $Template = @(),

                [object[]] $Known = @(),

                [int] $Managed = 1,

                [bool] $Loaded = $true
            )

            return [pscustomobject]@{
                MemberFqdn         = 'member.example.com'
                MemberTenantId     = $script:MemberId
                Mode               = 'reconciliation'
                ManagedCount       = $Managed
                Templates          = $Template
                KnownTemplates     = $Known
                TemplatesLoaded    = $Loaded
                NoTemplatesMessage = ''
                Group              = 'tenantGroupBank'
                Prefix             = 'Bnk'
                Error              = $null
            }
        }

        # Eine Beziehung, deren Snapshot die angegebenen Rollen (Anzeigename und ID) den Master-Gruppen gewährt.
        function New-GrantingRelationship {
            param(
                [Parameter(Mandatory)]
                [string] $Id,

                [string] $PolicyId = 'deleted-template',

                [string[]] $Role = @(),

                [string] $Status = 'active',

                [string] $CreatedType = 'approvedByAdmin'
            )

            $relationship = New-RawRelationship -Id $Id -PolicyId $PolicyId -Version 4 -Status $Status -CreatedType $CreatedType
            $assignments = @(
                foreach ($key in $Role) {
                    $definition = Get-TestRole -Key $key
                    [pscustomobject]@{ roleTemplates = @([pscustomobject]@{ id = $definition.Id; name = $definition.Name }) }
                }
            )
            $relationship.policySnapshot | Add-Member -NotePropertyName delegatedAdministrationRoleAssignments -NotePropertyValue $assignments

            return $relationship
        }

        function New-KnownTemplate {
            return @(
                [pscustomobject]@{ Id = 't0'; DisplayName = 'Bnk-Tier0-01' }
                [pscustomobject]@{ Id = 't1-empty'; DisplayName = 'Bnk-Tier1-01' }
                [pscustomobject]@{ Id = 'a0'; DisplayName = 'Atr-Tier0-01' }
                [pscustomobject]@{ Id = 'default'; DisplayName = 'default' }
            )
        }

        # Eine Mitglieder-Sitzung nach der Anmeldung; mit -Scope trägt das Token den optionalen Scope zum Beenden.
        function New-TerminationSession {
            param(
                [switch] $WithScope,

                [ValidateSet('RA', 'GA', 'None')]
                [string] $TerminationRole = 'RA',

                [switch] $Delegated,

                [string[]] $Held = @('TGA')
            )

            $session = New-ConnectedSession -Kind Member -Wids $Held

            if ($WithScope) {
                $session.Claims.Scopes = @($session.Claims.Scopes) + $script:TerminationScope
            }

            if ($Delegated) {
                $session.RoleName = $script:TgaName
                $session.RoleDefinitionId = $script:TgaId
                $session.RoleDelegated = $true
            }

            if ($TerminationRole -ne 'None') {
                $definition = Get-TestRole -Key $TerminationRole
                $session.TerminationRoleName = $definition.Name
                $session.TerminationRoleDefinitionId = $definition.Id
                $session.TerminationRoleDelegated = [bool] $Delegated
                $session.TerminationRoleReady = $true
            }

            return $session
        }

        function New-Candidate {
            param(
                [Parameter(Mandatory)]
                [string] $Id,

                [string] $PolicyId = 'deleted-template',

                [string] $Kind = 'Orphan',

                [string] $TemplateName = ''
            )

            return [pscustomobject]@{
                Id           = $Id
                PolicyId     = $PolicyId
                Version      = 4
                Kind         = $Kind
                TemplateName = $TemplateName
                RoleNames    = @()
                Relationship = $null
                Decision     = 'Confirmed'
            }
        }

        function Invoke-Termination {
            param(
                [Parameter(Mandatory)]
                [object[]] $Confirmed,

                [int] $TimeoutSeconds = 60
            )

            return Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                $terminationParameters = @{
                    MemberSession  = $script:MemberSession
                    MasterSession  = $script:MasterSession
                    Confirmed      = $Confirmed
                    MasterTenantId = $script:MasterId
                    MemberTenantId = $script:MemberId
                    MemberFqdn     = 'member.example.com'
                    TimeoutSeconds = $TimeoutSeconds
                }
                Invoke-RelationshipTermination @terminationParameters
            }
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:GovernanceRoleIds = @{}
        Mock Write-Log { $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message }) }
        Mock Start-Sleep {}
        $script:T0 = New-ManagedTemplate -Name 'Bnk-Tier0-01' -Id 't0' -Version 3
        $script:EmptyTemplate = New-ManagedTemplate -Name 'Bnk-Tier1-01' -Id 't1-empty' -Version 2 -Roles 0
        $script:MasterSession = New-TestSession -Kind Master
        $script:MemberSession = New-TestSession -Kind Member
    }

    Context 'Get-TerminationCandidate' {
        It 'offers only Orphan and Empty with status active and createdType approvedByAdmin, and never Current, Stale, OtherGroup, default, addOnTenant or the rest' {
            $staleTemplate = New-ManagedTemplate -Name 'Bnk-Tier2-01' -Id 't2-stale' -Version 3
            $relationships = @(
                New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'
                New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2
                New-RawRelationship -Id 'rel-current' -PolicyId 't0' -Version 3
                New-RawRelationship -Id 'rel-stale' -PolicyId 't2-stale' -Version 2
                New-RawRelationship -Id 'rel-other-group' -PolicyId 'a0'
                New-RawRelationship -Id 'rel-default' -PolicyId 'default'
                New-RawRelationship -Id 'rel-addon' -PolicyId 'deleted-2' -CreatedType 'addOnTenant'
                New-RawRelationship -Id 'rel-manual' -PolicyId 'deleted-3' -CreatedType 'manual'
                New-RawRelationship -Id 'rel-terminated' -PolicyId 'deleted-4' -Status 'terminated'
            )
            $reconciliation = Get-ReconciliationPlan -Template @($script:T0, $script:EmptyTemplate, $staleTemplate) -KnownTemplate (New-KnownTemplate) -Relationship $relationships

            $candidates = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true)

            # Das Skript meldet den createdType 'manual' als Orphan, bietet ihn aber nicht zum Beenden an.
            @($reconciliation.Orphan).Count | Should -Be 2
            @($reconciliation.Current).Count | Should -Be 1
            @($reconciliation.Stale).Count | Should -Be 1
            @($reconciliation.OtherGroup).Count | Should -Be 1
            $candidates.Id | Should -Be @('rel-orphan', 'rel-empty')
            $candidates.Kind | Should -Be @('Orphan', 'Empty')
            $candidates[0].TemplateName | Should -Be ''
            $candidates[1].TemplateName | Should -Be 'Bnk-Tier1-01'
            $candidates.Decision | Should -Be @('Offered', 'Offered')
        }

        It 'carries the policyId, the version and the distinct role names of the snapshot' {
            $relationship = New-GrantingRelationship -Id 'rel-roles' -PolicyId 'deleted-template' -Role @('TGA', 'RA', 'TGA')
            $reconciliation = Get-ReconciliationPlan -Template @($script:T0) -KnownTemplate (New-KnownTemplate) -Relationship @($relationship)

            $candidate = @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true)[0]

            $candidate.PolicyId | Should -Be 'deleted-template'
            $candidate.Version | Should -Be 4
            $candidate.RoleNames | Should -Be @($script:TgaName, $script:RaName)
        }

        It 'offers nothing without a template list that was read, even when every relationship looks like an Orphan' {
            $relationships = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'), (New-RawRelationship -Id 'rel-2' -PolicyId 'x2'))
            $reconciliation = Get-ReconciliationPlan -Template @() -KnownTemplate @() -Relationship $relationships

            @($reconciliation.Orphan).Count | Should -Be 2
            @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $false) | Should -BeNullOrEmpty
            @(Get-TerminationCandidate -Reconciliation $reconciliation) | Should -BeNullOrEmpty
            @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true).Count | Should -Be 2
        }

        It 'does not offer a relationship whose snapshot has no policyId: nobody can say that its template is missing' {
            $broken = [pscustomobject]@{ id = 'rel-broken'; status = 'active'; createdType = 'approvedByAdmin' }
            $reconciliation = Get-ReconciliationPlan -Template @($script:T0) -KnownTemplate (New-KnownTemplate) -Relationship @($broken)

            @($reconciliation.Orphan).Count | Should -Be 1
            @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true) | Should -BeNullOrEmpty
        }

        It 'does not offer a relationship with an unsafe ID' {
            $unsafe = New-RawRelationship -Id 'rel/../x' -PolicyId 'deleted-template'
            $reconciliation = Get-ReconciliationPlan -Template @($script:T0) -KnownTemplate (New-KnownTemplate) -Relationship @($unsafe)

            @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true) | Should -BeNullOrEmpty
        }
    }

    Context 'Test-TerminationEligible' {
        It 'accepts an active relationship with createdType approvedByAdmin, a readable policyId and a safe ID' {
            Test-TerminationEligible -Relationship (New-RawRelationship -Id 'rel-1' -PolicyId 'deleted-template') | Should -BeTrue
        }

        It 'refuses everything else: not active, the template default, addOnTenant, another createdType, no policyId, an unsafe ID, nothing' {
            Test-TerminationEligible -Relationship (New-RawRelationship -Id 'rel-1' -PolicyId 'x' -Status 'terminated') | Should -BeFalse -Because 'a terminated relationship'
            Test-TerminationEligible -Relationship (New-RawRelationship -Id 'rel-1' -PolicyId 'default') | Should -BeFalse -Because 'the template default'
            Test-TerminationEligible -Relationship (New-RawRelationship -Id 'rel-1' -PolicyId 'x' -CreatedType 'addOnTenant') | Should -BeFalse -Because 'addOnTenant'
            Test-TerminationEligible -Relationship (New-RawRelationship -Id 'rel-1' -PolicyId 'x' -CreatedType 'manual') | Should -BeFalse -Because 'another createdType'
            Test-TerminationEligible -Relationship ([pscustomobject]@{ id = 'rel-1'; status = 'active'; createdType = 'approvedByAdmin' }) | Should -BeFalse -Because 'no policyId'
            Test-TerminationEligible -Relationship (New-RawRelationship -Id 'rel/../x' -PolicyId 'x') | Should -BeFalse -Because 'an unsafe ID'
            Test-TerminationEligible -Relationship $null | Should -BeFalse -Because 'no relationship'
        }
    }

    Context 'Get-TerminationPromptContext' {
        BeforeAll {
            function Get-PromptCandidate {
                param(
                    [Parameter(Mandatory)]
                    [object] $Relationship
                )

                $reconciliation = Get-ReconciliationPlan -Template @($script:T0) -KnownTemplate (New-KnownTemplate) -Relationship @($Relationship)

                return @(Get-TerminationCandidate -Reconciliation $reconciliation -TemplatesLoaded $true)[0]
            }

            function Get-BoxText {
                param(
                    [Parameter(Mandatory)]
                    [object] $Context
                )

                $box = Get-ConsoleBox -Title 'Beenden 1 von 1' -Row @($Context.BoxRows) -Style ([pscustomobject]@{ Unicode = $true }) -Padding 6

                return (@($box.Segment | ForEach-Object { [string] $_.Text }) -join '')
            }
        }

        It 'takes the creation date from creationDateTime of the relationship and shows it in UTC and local time' {
            $relationship = New-GrantingRelationship -Id 'rel-created-1' -Role @('RA')
            $relationship | Add-Member -NotePropertyName creationDateTime -NotePropertyValue '2025-03-04T05:06:07Z'
            $candidate = Get-PromptCandidate -Relationship $relationship
            $utc = [DateTime]::new(2025, 3, 4, 5, 6, 7, [DateTimeKind]::Utc)
            $expected = '2025-03-04 05:06 UTC ({0:HH:mm} Ortszeit)' -f $utc.ToLocalTime()

            $context = Get-TerminationPromptContext -Candidate $candidate -Position 1 -Total 1 -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId

            $candidate.CreatedUtc | Should -Be $utc
            @($context.BoxRows | Where-Object Label -EQ 'Snapshot')[0].Text | Should -BeLike "*erstellt $expected"
            $context.Detail[1] | Should -BeLike "*, erstellt am $expected, Rollen:*"
            (@($context.Detail) + @($context.BoxRows.Text)) -join ' | ' | Should -Not -BeLike '*unbekannt*'
            (@($context.Detail) + @($context.BoxRows.Text)) -join ' | ' | Should -Not -BeLike '*nicht verfügbar*'
        }

        It 'prints "erstellt: nicht verfügbar" only when the relationship has no creationDateTime' {
            $candidate = Get-PromptCandidate -Relationship (New-GrantingRelationship -Id 'rel-created-2' -Role @('RA'))

            $context = Get-TerminationPromptContext -Candidate $candidate -Position 1 -Total 1 -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId

            $candidate.CreatedUtc | Should -BeNullOrEmpty
            @($context.BoxRows | Where-Object Label -EQ 'Snapshot')[0].Text | Should -BeLike '* erstellt: nicht verfügbar'
            $context.Detail[1] | Should -BeLike '*, erstellt: nicht verfügbar, Rollen:*'
            (@($context.Detail) + @($context.BoxRows.Text)) -join ' | ' | Should -Not -BeLike '*unbekannt*'
        }

        It 'prints the word "Hinweis" once in the box: the label carries it, the text of the row does not repeat it' {
            $carrier = New-GrantingRelationship -Id 'rel-carrier' -Role @('GA')
            $roleInUse = @([pscustomobject]@{ Name = $script:GaName; Id = $script:GaId })
            $candidate = Get-PromptCandidate -Relationship $carrier

            $context = Get-TerminationPromptContext -Candidate $candidate -Position 1 -Total 1 -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId -RoleInUse $roleInUse
            $boxText = Get-BoxText -Context $context

            $context.IsCarrier | Should -BeTrue
            $hintRows = @($context.BoxRows | Where-Object Label -EQ 'Hinweis')
            $hintRows.Count | Should -Be 1
            $hintRows[0].Text | Should -BeExactly "Diese Beziehung trägt die Rolle der aktuellen Sitzung ($script:GaName, Delegation) und wird zuletzt beendet."
            ([regex]::Matches($boxText, 'Hinweis')).Count | Should -Be 1
            ([regex]::Matches($boxText, 'Warnung')).Count | Should -Be 1 -Because 'the last relationship carries one warning row, also without a repeated word'
            @($context.Detail | Where-Object { $_ -like 'Hinweis:*' }).Count | Should -Be 1 -Because 'the plain-text line in the log file keeps its own prefix'
        }
    }

    Context 'Get-TerminationPromptContext: reason and typed confirmation' {
        It 'names the reason of an Orphan with the missing template ID and asks for the first 8 characters of the ID' {
            $candidate = New-Candidate -Id 'rel-12345678-orphan' -Kind 'Orphan'

            $context = Get-TerminationPromptContext -Candidate $candidate -Position 1 -Total 2 -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId

            $context.Detail[0] | Should -BeExactly "Beenden 1 von 2: Beziehung (ID: rel-12345678-orphan) mit dem Tenant member.example.com (Tenant-ID: $script:MemberId) — Grund: kein zugehöriges Template (fehlende Template-ID: deleted-template)."
            $context.ExpectedInput | Should -BeExactly 'rel-1234'
            $context.Prompt | Should -BeExactly "Beenden 1 von 2: Zum Beenden der Beziehung rel-12345678-orphan die ersten 8 Zeichen der Beziehungs-ID eingeben ('rel-1234'); jede andere Eingabe oder Leerzeile bedeutet Nein (Vorgabe: Nein):"
            @($context.BoxRows | Where-Object Label -EQ 'Grund')[0].Text | Should -BeExactly 'kein zugehöriges Template (fehlende Template-ID: deleted-template)'
        }

        It 'names the reason of an Empty relationship with the template name; a shorter ID is typed in full' {
            $candidate = New-Candidate -Id 'rel-2' -PolicyId 't1-empty' -Kind 'Empty' -TemplateName 'Bnk-Tier1-01'

            $context = Get-TerminationPromptContext -Candidate $candidate -Position 2 -Total 2 -MemberFqdn 'member.example.com' -MemberTenantId $script:MemberId

            $context.Detail[0] | Should -BeExactly "Beenden 2 von 2: Beziehung (ID: rel-2) mit dem Tenant member.example.com (Tenant-ID: $script:MemberId) — Grund: leeres Template Bnk-Tier1-01."
            $context.ExpectedInput | Should -BeExactly 'rel-2'
            $context.Prompt | Should -BeLike "*die ersten 5 Zeichen der Beziehungs-ID eingeben ('rel-2')*"
        }
    }

    Context 'Test-InteractiveHost' {
        BeforeAll {
            function Invoke-HostCheck {
                param(
                    [bool] $UserInteractive = $true,
                    [string[]] $CommandLineArgument = @('pwsh', '-NoProfile', '-File', 'run.ps1'),
                    [string] $HostName = 'ConsoleHost',
                    [scriptblock] $TestInputRedirected = { $false }
                )

                return Test-InteractiveHost -UserInteractive $UserInteractive -CommandLineArgument $CommandLineArgument -HostName $HostName -TestInputRedirected $TestInputRedirected
            }
        }

        It 'is true for a console with a user interface, without -NonInteractive and with input that is not redirected' {
            Invoke-HostCheck | Should -BeTrue
        }

        It 'is false for a process without a user interface' {
            Invoke-HostCheck -UserInteractive $false | Should -BeFalse
        }

        It 'is false when the process was started with -NonInteractive, also abbreviated or with a slash' {
            foreach ($argument in @('-NonInteractive', '-noni', '-NONINTERACTIVE', '/NonInteractive')) {
                Invoke-HostCheck -CommandLineArgument @('pwsh', '-NoProfile', $argument, '-File', 'run.ps1') | Should -BeFalse -Because $argument
            }
        }

        It 'is false for a console whose input is redirected, and when that cannot be determined' {
            Invoke-HostCheck -TestInputRedirected { $true } | Should -BeFalse
            Invoke-HostCheck -TestInputRedirected { throw 'kein Zugriff auf die Konsole' } | Should -BeFalse
        }

        It 'looks at the redirection only for the console: another host (an editor) keeps its own way to ask' {
            Invoke-HostCheck -HostName 'Visual Studio Code Host' -TestInputRedirected { $true } | Should -BeTrue
        }
    }

    Context 'Get-TerminationPromptMode' {
        It 'is Ask in an interactive session with the default confirm preference' {
            Mock Test-InteractiveHost { $true }

            Get-TerminationPromptMode | Should -Be 'Ask'
        }

        It 'is WhatIf under -WhatIf, even with -Confirm:$false' {
            Mock Test-InteractiveHost { $true }

            $mode = & {
                $WhatIfPreference = $true
                $ConfirmPreference = 'None'
                Get-TerminationPromptMode
            }

            $mode | Should -Be 'WhatIf'
        }

        It 'is ConfirmOff with -Confirm:$false: here that never means yes' {
            Mock Test-InteractiveHost { $true }

            $mode = & {
                $ConfirmPreference = 'None'
                Get-TerminationPromptMode
            }

            $mode | Should -Be 'ConfirmOff'
        }

        It 'is NonInteractive when the session is not interactive' {
            Mock Test-InteractiveHost { $false }

            Get-TerminationPromptMode | Should -Be 'NonInteractive'
        }
    }

    Context 'Read-TerminationAnswer' {
        BeforeAll {
            function New-FakeHostUi {
                param([object] $Answer = '', [switch] $Throw)

                $ui = [pscustomobject]@{ Calls = [System.Collections.Generic.List[object]]::new(); Answer = $Answer; Throw = [bool] $Throw }
                $ui | Add-Member -MemberType ScriptMethod -Name ReadLine -Value {
                    $this.Calls.Add('ReadLine')

                    if ($this.Throw) {
                        throw 'Der Host unterstützt keine Rückfrage.'
                    }

                    return $this.Answer
                }

                return $ui
            }
        }

        It 'returns the typed input unchanged and treats empty input as No through Test-TerminationConfirmation' {
            $parameters = @{
                RelationshipId = 'rel-12345678'
                ExpectedInput  = 'rel-1234'
                Prompt         = 'Beziehung bestätigen?'
            }
            $typed = Read-TerminationAnswer @parameters -HostUi (New-FakeHostUi -Answer 'rel-1234')
            $typed | Should -Be 'rel-1234'
            Test-TerminationConfirmation -TypedInput $typed -ExpectedInput 'rel-1234' | Should -BeTrue

            $empty = Read-TerminationAnswer @parameters -HostUi (New-FakeHostUi -Answer '')
            Test-TerminationConfirmation -TypedInput $empty -ExpectedInput 'rel-1234' | Should -BeFalse
        }

        It 'accepts only the exact 8-character prefix; arbitrary text and empty input mean No' {
            Test-TerminationConfirmation -TypedInput 'rel-1234' -ExpectedInput 'rel-1234' | Should -BeTrue
            Test-TerminationConfirmation -TypedInput 'rel-12345' -ExpectedInput 'rel-1234' | Should -BeFalse
            Test-TerminationConfirmation -TypedInput 'ja' -ExpectedInput 'rel-1234' | Should -BeFalse
            Test-TerminationConfirmation -TypedInput '' -ExpectedInput 'rel-1234' | Should -BeFalse
        }

        It 'treats a host that cannot read as No and says so in a WARNING' {
            $parameters = @{
                RelationshipId = 'rel-12345678'
                ExpectedInput  = 'rel-1234'
                Prompt         = 'Beziehung bestätigen?'
            }
            $answer = Read-TerminationAnswer @parameters -HostUi (New-FakeHostUi -Throw)

            $answer | Should -Be ''
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like 'Die Rückfrage zum Beenden konnte nicht gelesen werden und gilt als Nein: *Der Host unterstützt keine Rückfrage.*' }).Count | Should -Be 1
        }
    }

    Context 'Invoke-TerminationPhase: discovery, one typed question per relationship, re-check after a Yes' {
        BeforeAll {
            function Invoke-Phase {
                param(
                    [object] $Plan = $null,

                    [int] $PlannedNewCount = 0,

                    [object[]] $InitialCandidates = @()
                )

                if ($null -eq $Plan) {
                    $Plan = New-ScanPlan -Template $script:PhaseTemplates -Known $script:PhaseKnown
                }

                return Use-GovernanceSession -Session $script:MemberSession -ScriptBlock {
                    $phaseParameters = @{
                        MemberSession     = $script:MemberSession
                        MasterSession     = $script:MasterSession
                        Plan              = $Plan
                        InitialCandidates = $InitialCandidates
                        PlannedNewCount   = $PlannedNewCount
                        TimeoutSeconds    = 60
                    }
                    Invoke-TerminationPhase @phaseParameters
                }
            }

            function Get-LoggedMessage {
                return @($script:Logged | ForEach-Object { $_.Message })
            }
        }

        BeforeEach {
            $script:DeclinedTerminations = @{}
            $script:MemberSession = New-TerminationSession -WithScope
            $script:PhaseTemplates = @($script:T0, $script:EmptyTemplate)
            $script:PhaseKnown = @(New-KnownTemplate)
            $script:Relationships = @()
            $script:PromptMode = 'Ask'
            # Je Frage die nächste Antwort: $true tippt die erwarteten Zeichen, $false eine Leerzeile, alles andere wörtlich.
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            # Ein Haken für Tests: Der Master ändert etwas, nachdem der Operator geantwortet hat.
            $script:AfterAnswer = $null
            $script:Asked = [System.Collections.Generic.List[object]]::new()
            $script:Patched = [System.Collections.Generic.List[string]]::new()
            Mock Get-GovernanceRelationship { @($script:Relationships) }
            Mock Get-TerminationPromptMode { $script:PromptMode }
            Mock Read-TerminationAnswer {
                $script:Asked.Add([pscustomobject]@{ RelationshipId = $RelationshipId; ExpectedInput = $ExpectedInput; Prompt = $Prompt; Detail = @($Detail) })
                $answer = if ($script:Answers.Count -gt 0) { $script:Answers.Dequeue() } else { $false }

                if ($null -ne $script:AfterAnswer) {
                    & $script:AfterAnswer
                }

                if ($answer -is [bool]) {
                    if ($answer) {
                        return $ExpectedInput
                    }

                    return ''
                }

                return $answer
            }
            Mock Assert-SessionLifetime { [pscustomobject]@{ RemainingMinutes = 50; LimitedBy = 'Token'; LimitUtc = [datetime]::UtcNow.AddMinutes(50) } }
            Mock Stop-GovernanceRelationship { $script:Patched.Add($RelationshipId) }
            Mock Confirm-RelationshipTerminated { [pscustomobject]@{ Terminated = $true; Status = 'terminated'; Found = $true } }
            Mock Get-ManagedTemplate {
                foreach ($known in @($script:PhaseKnown)) {
                    $AllTemplate.Add($known)
                }

                return @($script:PhaseTemplates)
            }
        }

        It 'asks nothing when the template list was not read, even when every relationship looks like an Orphan' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'), (New-RawRelationship -Id 'rel-2' -PolicyId 'x2'))

            $result = Invoke-Phase -Plan (New-ScanPlan -Loaded $false)

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            $script:Patched.Count | Should -Be 0
            $result.Terminated | Should -Be 0
            $result.Skipped | Should -Be 0
            Get-LoggedMessage | Should -Contain 'member.example.com: Nach dem erneuten Lesen der aktiven Beziehungen liegt keine zu beendende Beziehung (Orphan oder Empty) mehr vor.'
        }

        It 'never offers a current relationship, OtherGroup, default, addOnTenant or another createdType' {
            $script:Relationships = @(
                New-RawRelationship -Id 'rel-current' -PolicyId 't0' -Version 3
                New-RawRelationship -Id 'rel-other-group' -PolicyId 'a0'
                New-RawRelationship -Id 'rel-default' -PolicyId 'default'
                New-RawRelationship -Id 'rel-addon' -PolicyId 'deleted-2' -CreatedType 'addOnTenant'
                New-RawRelationship -Id 'rel-manual' -PolicyId 'deleted-3' -CreatedType 'manual'
            )

            $result = Invoke-Phase

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            $script:Patched.Count | Should -Be 0
            $result.Declined | Should -Be 0
        }

        It 'reads the relationships of the Member again in the Master and asks nothing when no Orphan and no Empty relationship is left' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-current' -PolicyId 't0' -Version 3))

            $result = Invoke-Phase

            Should -Invoke Get-GovernanceRelationship -Times 1 -Exactly -ParameterFilter { $GovernedTenantId -eq $script:MemberId -and $GoverningTenantId -eq $script:MasterId }
            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            $result.Terminated | Should -Be 0
            $result.Skipped | Should -Be 0
            Get-LoggedMessage | Should -Contain 'member.example.com: Nach dem erneuten Lesen der aktiven Beziehungen liegt keine zu beendende Beziehung (Orphan oder Empty) mehr vor.'
        }

        It 'asks once per relationship, one after the other, with the expected input, the reason and the snapshot, and terminates only the confirmed one' {
            $script:Relationships = @(
                (New-GrantingRelationship -Id 'rel-orphan' -PolicyId 'deleted-template' -Role @('TGA', 'RA'))
                (New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2)
                (New-RawRelationship -Id 'rel-current' -PolicyId 't0' -Version 3)
            )
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($false)

            $result = Invoke-Phase

            $script:Asked.Count | Should -Be 2
            $script:Asked.RelationshipId | Should -BeExactly @('rel-orphan', 'rel-empty')
            $script:Asked.ExpectedInput | Should -BeExactly @('rel-orph', 'rel-empt')
            $script:Asked[0].Detail[0] | Should -BeExactly "Beenden 1 von 2: Beziehung (ID: rel-orphan) mit dem Tenant member.example.com (Tenant-ID: $script:MemberId) — Grund: kein zugehöriges Template (fehlende Template-ID: deleted-template)."
            $script:Asked[0].Detail[1] | Should -BeExactly "Snapshot der Beziehung: policyId 'deleted-template', Version 4, erstellt: nicht verfügbar, Rollen: $script:TgaName, $script:RaName, Anwendungen: keine."
            $script:Asked[1].Detail[0] | Should -BeExactly "Beenden 2 von 2: Beziehung (ID: rel-empty) mit dem Tenant member.example.com (Tenant-ID: $script:MemberId) — Grund: leeres Template Bnk-Tier1-01."
            $script:Asked[1].Detail[1] | Should -BeExactly "Snapshot der Beziehung: policyId 't1-empty', Version 2, erstellt: nicht verfügbar, Rollen: keine, Anwendungen: keine."
            $script:Asked[0].Detail | Should -Contain "Beenden entfernt, was diese Beziehung im Member-Tenant bereitgestellt hat ($script:TgaName, $script:RaName). Das ist nicht umkehrbar."
            $result.Terminated | Should -Be 1
            $result.Declined | Should -Be 1
            $result.Skipped | Should -Be 0
            @($result.Failed).Count | Should -Be 0
            $script:Patched | Should -Be @('rel-orphan')
            # Nach dem Ja liest der Master die Templates der Gruppe erneut; nach dem Nein liest er nichts mehr.
            Should -Invoke Get-ManagedTemplate -Times 1 -Exactly -ParameterFilter { $Prefix -eq 'Bnk' }
        }

        It 'treats anything but exactly the first 8 characters of the relationship ID as No' {
            $script:Relationships = @(
                New-RawRelationship -Id 'aaaaaaaa-1' -PolicyId 'x1'
                New-RawRelationship -Id 'bbbbbbbb-2' -PolicyId 'x2'
                New-RawRelationship -Id 'cccccccc-3' -PolicyId 'x3'
                New-RawRelationship -Id 'dddddddd-4' -PolicyId 'x4'
                New-RawRelationship -Id 'eeeeeeee-5' -PolicyId 'x5'
                New-RawRelationship -Id 'ffffffff-6' -PolicyId 'x6'
            )

            foreach ($answer in @($null, 'ja', 1, 'DDDDDDDD', ' eeeeeeee', 'ffffffff-6')) {
                $script:Answers.Enqueue($answer)
            }

            $result = Invoke-Phase

            $script:Asked.Count | Should -Be 6
            $result.Terminated | Should -Be 0
            $result.Declined | Should -Be 6
            $script:Patched.Count | Should -Be 0
            $script:DeclinedTerminations['member.example.com'].Count | Should -Be 6
        }

        It 'logs every decision with relationship ID, policyId, template, typed answer and result' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2))
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue('nein')

            $null = Invoke-Phase

            $lines = Get-LoggedMessage
            $lines | Should -Contain "member.example.com: Beziehung rel-orphan (policyId 'deleted-template', Template (keines)): Eingabe 'rel-orph' stimmt mit 'rel-orph' überein — Antwort: Ja, Ergebnis: zum Beenden bestätigt."
            $lines | Should -Contain "member.example.com: Beziehung rel-orphan (policyId 'deleted-template', Template (keines)): Antwort 'rel-orph', Ergebnis: beendet (Status im Master: terminated)."
            $lines | Should -Contain "member.example.com: Beziehung rel-empty (policyId 't1-empty', Template 'Bnk-Tier1-01'): Eingabe 'nein' (erwartet: 'rel-empt') — Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv."
        }

        It 'adds the warning line for the last active relationship except default, and none while another one remains' {
            $warning = "Warnung: Dies ist die letzte aktive Beziehung außer 'default'; danach besteht im Member keine aktive Beziehung mehr außer 'default'."
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-default' -PolicyId 'default'))

            $null = Invoke-Phase

            $script:Asked[0].Detail | Should -Contain $warning

            $script:Asked.Clear()
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-current' -PolicyId 't0' -Version 3))

            $null = Invoke-Phase

            @($script:Asked[0].Detail | Where-Object { $_ -like 'Warnung:*' }).Count | Should -Be 0
        }

        It 'counts the relationships terminated before: the second of two confirmed orphans is the last one' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-1-aaaa' -PolicyId 'x1'), (New-RawRelationship -Id 'rel-2-bbbb' -PolicyId 'x2'))
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($true)

            $result = Invoke-Phase

            @($script:Asked[0].Detail | Where-Object { $_ -like 'Warnung:*' }).Count | Should -Be 0
            @($script:Asked[1].Detail | Where-Object { $_ -like 'Warnung:*' }).Count | Should -Be 1
            $result.Terminated | Should -Be 2
            $script:Patched | Should -Be @('rel-1-aaaa', 'rel-2-bbbb')
        }

        It 'offers an Orphan even when the group has no managed templates at all, but never a relationship of another group' {
            $script:PhaseTemplates = @()
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-other' -PolicyId 'a0'))
            $script:Answers.Enqueue($true)

            $result = Invoke-Phase -Plan (New-ScanPlan -Template @() -Known $script:PhaseKnown -Managed 0)

            $script:Asked.RelationshipId | Should -Be @('rel-orphan')
            $result.Terminated | Should -Be 1
            $script:Patched | Should -Be @('rel-orphan')
        }

        It 'under -WhatIf lists every question with all details and asks, sends and terminates nothing' {
            $script:PromptMode = 'WhatIf'
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2))

            $result = Invoke-Phase

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            Should -Invoke Stop-GovernanceRelationship -Times 0 -Exactly
            Should -Invoke Get-ManagedTemplate -Times 0 -Exactly
            $result.Terminated | Should -Be 0
            $result.Skipped | Should -Be 0
            $result.Declined | Should -Be 0
            $lines = Get-LoggedMessage
            $lines | Should -Contain "WhatIf: member.example.com: Beenden 1 von 2: Beziehung (ID: rel-orphan) mit dem Tenant member.example.com (Tenant-ID: $script:MemberId) — Grund: kein zugehöriges Template (fehlende Template-ID: deleted-template)."
            $lines | Should -Contain "WhatIf: member.example.com: Snapshot der Beziehung: policyId 't1-empty', Version 2, erstellt: nicht verfügbar, Rollen: keine, Anwendungen: keine."
            @($lines | Where-Object { $_ -like "WhatIf: member.example.com: Beenden 2 von 2: Zum Beenden der Beziehung rel-empty die ersten 8 Zeichen der Beziehungs-ID eingeben ('rel-empt')*" }).Count | Should -Be 1
            $lines | Should -Contain 'WhatIf: member.example.com: 2 Frage(n) zum Beenden aufgelistet; es wird nichts gefragt, nichts gesendet und nichts beendet.'
        }

        It 'under -WhatIf counts a relationship the run would create as remaining: no warning for the last relationship then' {
            $script:PromptMode = 'WhatIf'
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))

            $null = Invoke-Phase

            @(Get-LoggedMessage | Where-Object { $_ -like 'WhatIf: member.example.com: Warnung: Dies ist die letzte aktive Beziehung*' }).Count | Should -Be 1

            $script:Logged.Clear()

            $null = Invoke-Phase -PlannedNewCount 1

            @(Get-LoggedMessage | Where-Object { $_ -like 'WhatIf: member.example.com: Warnung:*' }).Count | Should -Be 0
        }

        It 'with <Mode> asks nothing, terminates nothing and warns once that candidates exist' -ForEach @(
            @{ Mode = 'ConfirmOff'; Reason = 'Mit -Confirm:$false wird nicht nachgefragt' }
            @{ Mode = 'NonInteractive'; Reason = 'Die Sitzung ist nicht interaktiv; es wird nicht nachgefragt' }
        ) {
            $script:PromptMode = $Mode
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2))

            $result = Invoke-Phase

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            Should -Invoke Stop-GovernanceRelationship -Times 0 -Exactly
            $result.Terminated | Should -Be 0
            $result.Skipped | Should -Be 0
            $result.Declined | Should -Be 0
            $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
            $warnings.Count | Should -Be 1
            $warnings[0].Message | Should -BeExactly "member.example.com: Es wurden 2 verwaiste oder leere Beziehung(en) zum Beenden festgestellt: rel-orphan (Orphan, policyId 'deleted-template', Template (keines)); rel-empty (Empty, policyId 't1-empty', Template 'Bnk-Tier1-01'). $Reason, und nichts wird beendet."
        }

        It 'asks nothing and counts the candidates found earlier as skipped when the relationships cannot be read again' {
            Mock Get-GovernanceRelationship { throw (New-TestGraphError -StatusCode 500 -Code 'InternalError' -Message 'Der Dienst ist nicht verfügbar.') }
            $initial = @((New-Candidate -Id 'rel-1' -PolicyId 'x1'), (New-Candidate -Id 'rel-2' -PolicyId 'x2'))

            $result = Invoke-Phase -InitialCandidates $initial

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            $result.Terminated | Should -Be 0
            $result.Skipped | Should -Be 2
            $pattern = "member.example.com: Die aktiven Beziehungen konnten in der Phase BEENDEN im Master nicht erneut gelesen werden (*Der Dienst ist nicht verfügbar*); es wird nichts gefragt und nichts beendet (TerminationSkipped = 2): rel-1 (Orphan, policyId 'x1', Template (keines)); rel-2 (Orphan, policyId 'x2', Template (keines))."
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like $pattern }).Count | Should -Be 1
        }

        It 'reads the templates again only after a Yes: a No reads nothing more and is recorded as declined' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))
            $script:Answers.Enqueue('')

            $result = Invoke-Phase

            Should -Invoke Get-ManagedTemplate -Times 0 -Exactly
            Should -Invoke Get-GovernanceRelationship -Times 1 -Exactly
            $result.Declined | Should -Be 1
            $script:DeclinedTerminations['member.example.com'] | Should -Be @("Beziehung rel-orphan (policyId 'deleted-template', Template (keines))")
            Get-LoggedMessage | Should -Contain "member.example.com: Beziehung rel-orphan (policyId 'deleted-template', Template (keines)): Eingabe (leer) (erwartet: 'rel-orph') — Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv."
        }

        It 'reads the templates again after a Yes and does not terminate an Empty relationship whose template has roles now' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2), (New-RawRelationship -Id 'rel-current' -PolicyId 't0' -Version 3))
            $script:Answers.Enqueue($true)
            $script:AfterAnswer = { $script:PhaseTemplates = @($script:T0, (New-ManagedTemplate -Name 'Bnk-Tier1-01' -Id 't1-empty' -Version 3 -Roles 1)) }

            $result = Invoke-Phase

            Should -Invoke Stop-GovernanceRelationship -Times 0 -Exactly
            Should -Invoke Get-ManagedTemplate -Times 1 -Exactly -ParameterFilter { $Prefix -eq 'Bnk' }
            $result.Terminated | Should -Be 0
            @($result.Failed).Count | Should -Be 0
            $result.Skipped | Should -Be 1
            $reason = "Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall 'Empty' mehr (ein Template oder die Beziehung hat sich seit der Rückfrage geändert); sie wird nicht beendet"
            $line = "member.example.com: Beziehung rel-empty (policyId 't1-empty', Template 'Bnk-Tier1-01'): Antwort 'rel-empt', Ergebnis: übersprungen ($reason)."
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -eq $line }).Count | Should -Be 1
        }

        It 'does not terminate an Orphan whose template exists again after the Yes' {
            $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))
            $script:Answers.Enqueue($true)
            $script:AfterAnswer = { $script:PhaseKnown = @(New-KnownTemplate) + @([pscustomobject]@{ Id = 'deleted-template'; DisplayName = 'Rss-Tier0-01' }) }

            $result = Invoke-Phase

            Should -Invoke Stop-GovernanceRelationship -Times 0 -Exactly
            $result.Terminated | Should -Be 0
            $result.Skipped | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "member.example.com: Beziehung rel-orphan (*): Antwort 'rel-orph', Ergebnis: übersprungen (*kein Fall 'Orphan' mehr*)." }).Count | Should -Be 1
        }

        Context 'prerequisites, checked before the first question' {
            It 'asks nothing when the scope is missing: one WARNING with tenant, account, the missing scope and the list, and TerminationSkipped' {
                $script:MemberSession = New-TerminationSession
                $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'), (New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2))

                $result = Invoke-Phase

                Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
                Should -Invoke Stop-GovernanceRelationship -Times 0 -Exactly
                $result.Terminated | Should -Be 0
                $result.Declined | Should -Be 0
                $result.Skipped | Should -Be 2
                @($result.Failed).Count | Should -Be 0
                $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
                $warnings.Count | Should -Be 1
                $warnings[0].Message | Should -BeExactly (
                    "Voraussetzung zum Beenden nicht erfüllt im Tenant 'member.example.com' ($script:MemberId) für das Konto 'admin@member.example.com': " +
                    'Es fehlt: Berechtigung TenantGovernance-Relationship.ReadWrite.All im Token (Voraussetzung; die Administratoreinwilligung wird vorab durch Atruvia bereitgestellt). ' +
                    'Es wird nichts gefragt und nichts beendet (Ergebnis: TerminationSkipped = 2). ' +
                    "Angeboten worden wären: rel-orphan (Orphan, policyId 'deleted-template', Template (keines)); rel-empty (Empty, policyId 't1-empty', Template 'Bnk-Tier1-01')."
                )
            }

            It 'asks nothing when no termination role is active or eligible in PIM, and names the roles' {
                $script:MemberSession = New-TerminationSession -WithScope -TerminationRole None
                Mock Get-SignedInPrincipalId { $script:PrincipalId }
                Mock Get-GovernanceRoleInstance { @() }
                $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))

                $result = Invoke-Phase

                Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
                $result.Skipped | Should -Be 1
                $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
                $warnings.Count | Should -Be 1
                $warnings[0].Message | Should -BeLike "Voraussetzung zum Beenden nicht erfüllt im Tenant 'member.example.com' (*) für das Konto 'admin@member.example.com': Es fehlt: aktive oder in PIM aktivierbare Rolle '$script:RaName' (ersatzweise '$script:GaName'; '$script:TgaName' genügt nicht). Es wird nichts gefragt*"
            }

            It 'asks nothing when one of the sessions has too little time left, and names the reason' {
                Mock Assert-SessionLifetime { throw 'Die Restlaufzeit für den Master beträgt nur 3 Minuten.' } -ParameterFilter { $Session.Kind -eq 'Master' }
                $script:Relationships = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))

                $result = Invoke-Phase

                Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
                $script:Patched.Count | Should -Be 0
                $result.Skipped | Should -Be 1
                Should -Invoke Assert-SessionLifetime -Times 1 -Exactly -ParameterFilter { $Session.Kind -eq 'Member' -and $MinimumMinutes -eq 5 -and $IncludeTerminationRole }
                @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Es fehlt: Die Restlaufzeit für den Master beträgt nur 3 Minuten.*(Ergebnis: TerminationSkipped = 1)*' }).Count | Should -Be 1
            }
        }
    }

    Context 'Stop-GovernanceRelationship' {
        BeforeEach {
            Mock Invoke-Graph {}
        }

        It 'sends PATCH status = terminated to the relationship in v1.0, through Invoke-Graph, in the Member session' {
            Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Stop-GovernanceRelationship -RelationshipId 'rel-1' }

            Should -Invoke Invoke-Graph -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'PATCH' -and $Uri -eq "$($script:GraphV1)/directory/tenantGovernance/governanceRelationships/rel-1" -and $Body.status -eq 'terminated' -and @($Body.Keys).Count -eq 1
            }
        }

        It 'never uses beta' {
            Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Stop-GovernanceRelationship -RelationshipId 'rel-1' }

            Should -Invoke Invoke-Graph -Times 0 -Exactly -ParameterFilter { $Uri -match '/beta/' }
        }

        It 'refuses to run in the Master session and sends nothing' {
            { Use-GovernanceSession -Session $script:MasterSession -ScriptBlock { Stop-GovernanceRelationship -RelationshipId 'rel-1' } } |
                Should -Throw -ExpectedMessage '*Stop-GovernanceRelationship gehört in die Member-Sitzung*'

            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'refuses an ID that is not safe in a URL' {
            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Stop-GovernanceRelationship -RelationshipId 'rel/../x' } } |
                Should -Throw -ExpectedMessage '*Ungültige Beziehungs-ID*'

            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'passes a refusal of Graph on and does not try again' {
            Mock Invoke-Graph { throw (New-TestGraphError -StatusCode 400 -Code 'BadRequest' -Message 'Nicht möglich.') }

            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Stop-GovernanceRelationship -RelationshipId 'rel-1' } } | Should -Throw

            Should -Invoke Invoke-Graph -Times 1 -Exactly
        }
    }

    Context 'Confirm-RelationshipTerminated' {
        BeforeEach {
            $script:Reads = 0
            $script:StatusSequence = @('active', 'terminated')
        }

        It 'waits with backoff until the relationship is no longer active and names the status' {
            Mock Get-GovernanceRelationship {
                $index = [Math]::Min($script:Reads, $script:StatusSequence.Count - 1)
                $script:Reads++

                @((New-RawRelationship -Id 'rel-1' -PolicyId 'x' -Status $script:StatusSequence[$index]))
            }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-RelationshipTerminated -RelationshipId 'rel-1' -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 60
            }

            $result.Terminated | Should -BeTrue
            $result.Status | Should -Be 'terminated'
            $result.Found | Should -BeTrue
            $script:Reads | Should -Be 2
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 2 }
        }

        It 'counts a relationship that no longer appears in the Master as terminated' {
            Mock Get-GovernanceRelationship { @((New-RawRelationship -Id 'rel-other' -PolicyId 'x')) }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-RelationshipTerminated -RelationshipId 'rel-1' -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 60
            }

            $result.Terminated | Should -BeTrue
            $result.Found | Should -BeFalse
        }

        It 'gives up after the timeout while the relationship stays active' {
            Mock Get-GovernanceRelationship { @((New-RawRelationship -Id 'rel-1' -PolicyId 'x')) }

            $result = Use-GovernanceSession -Session $script:MasterSession -ScriptBlock {
                Confirm-RelationshipTerminated -RelationshipId 'rel-1' -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 10
            }

            $result.Terminated | Should -BeFalse
            $result.Status | Should -Be 'active'
        }

        It 'belongs in the Master session' {
            Mock Get-GovernanceRelationship { @() }

            { Use-GovernanceSession -Session $script:MemberSession -ScriptBlock { Confirm-RelationshipTerminated -RelationshipId 'rel-1' -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -TimeoutSeconds 10 } } |
                Should -Throw -ExpectedMessage '*Confirm-RelationshipTerminated gehört in die Master-Sitzung*'
        }
    }

    Context 'Select-CurrentTermination: re-check after a confirmed answer, before the PATCH' {
        BeforeAll {
            function Invoke-Selection {
                param(
                    [Parameter(Mandatory)]
                    [object[]] $Confirmed,

                    [string] $Prefix = 'Bnk'
                )

                return Select-CurrentTermination -Confirmed $Confirmed -MasterSession $script:MasterSession -Prefix $Prefix -MasterTenantId $script:MasterId -MemberTenantId $script:MemberId -MemberFqdn 'member.example.com'
            }
        }

        BeforeEach {
            $script:FreshTemplates = @($script:T0, $script:EmptyTemplate)
            $script:FreshKnown = @(New-KnownTemplate)
            $script:Fresh = @()
            Mock Get-ManagedTemplate {
                foreach ($known in @($script:FreshKnown)) {
                    $AllTemplate.Add($known)
                }

                return @($script:FreshTemplates)
            }
            Mock Get-GovernanceRelationship { @($script:Fresh) }
        }

        It 'reads the templates of the group and the relationships of the Member again, in the Master session, and lets a candidate go on that is still the same case' {
            $script:Fresh = @(
                New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'
                New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2
            )

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-orphan'), (New-Candidate -Id 'rel-empty' -PolicyId 't1-empty' -Kind 'Empty' -TemplateName 'Bnk-Tier1-01'))

            $selection.Proceed.Id | Should -Be @('rel-orphan', 'rel-empty')
            @($selection.Skipped).Count | Should -Be 0
            $selection.Relationship.id | Should -Be @('rel-orphan', 'rel-empty')
            Should -Invoke Get-ManagedTemplate -Times 1 -Exactly -ParameterFilter { $Prefix -eq 'Bnk' }
            Should -Invoke Get-GovernanceRelationship -Times 1 -Exactly -ParameterFilter { $GovernedTenantId -eq $script:MemberId -and $GoverningTenantId -eq $script:MasterId }
        }

        It 'does not terminate an Empty relationship whose template has roles now, and logs it with ID, policyId, template, answer and result' {
            $script:FreshTemplates = @($script:T0, (New-ManagedTemplate -Name 'Bnk-Tier1-01' -Id 't1-empty' -Version 3 -Roles 1))
            $script:Fresh = @((New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2))

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-empty' -PolicyId 't1-empty' -Kind 'Empty' -TemplateName 'Bnk-Tier1-01'))

            @($selection.Proceed).Count | Should -Be 0
            $selection.Skipped.Candidate.Id | Should -Be @('rel-empty')
            $reason = "Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall 'Empty' mehr (ein Template oder die Beziehung hat sich seit der Rückfrage geändert); sie wird nicht beendet"
            $selection.Skipped[0].Reason | Should -BeExactly $reason
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -eq "member.example.com: Beziehung rel-empty (policyId 't1-empty', Template 'Bnk-Tier1-01'): Antwort 'rel-empt', Ergebnis: übersprungen ($reason)." }).Count | Should -Be 1
        }

        It 'does not terminate an Orphan whose policyId belongs to a template now' {
            $script:FreshKnown = @(New-KnownTemplate) + @([pscustomobject]@{ Id = 'deleted-template'; DisplayName = 'Rss-Tier0-01' })
            $script:Fresh = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-orphan'))

            @($selection.Proceed).Count | Should -Be 0
            $selection.Skipped.Candidate.Id | Should -Be @('rel-orphan')
            $selection.Skipped[0].Reason | Should -BeLike "Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall 'Orphan' mehr*"
        }

        It 'does not terminate a relationship whose policyId changed since the question' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'another-deleted-template'))

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-orphan' -PolicyId 'deleted-template'))

            @($selection.Proceed).Count | Should -Be 0
            @($selection.Skipped).Count | Should -Be 1
        }

        It 'does not terminate an Empty candidate that is an Orphan now (its template is gone): the question named another case' {
            $script:FreshTemplates = @($script:T0)
            $script:FreshKnown = @(New-KnownTemplate | Where-Object { $_.Id -ne 't1-empty' })
            $script:Fresh = @((New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2))

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-empty' -PolicyId 't1-empty' -Kind 'Empty' -TemplateName 'Bnk-Tier1-01'))

            @($selection.Proceed).Count | Should -Be 0
            $selection.Skipped[0].Reason | Should -BeLike "*kein Fall 'Empty' mehr*"
        }

        It 'lets a relationship go on that is no longer active or no longer listed: Invoke-RelationshipTermination counts it as gone' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template' -Status 'terminated'))

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-orphan'), (New-Candidate -Id 'rel-missing'))

            $selection.Proceed.Id | Should -Be @('rel-orphan', 'rel-missing')
            @($selection.Skipped).Count | Should -Be 0
        }

        It 'terminates nothing when the Master delivers no template at all: an empty list is no basis for any relationship' {
            $script:FreshTemplates = @()
            $script:FreshKnown = @()
            $script:Fresh = @((New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'))

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-orphan'))

            @($selection.Proceed).Count | Should -Be 0
            $selection.Skipped.Candidate.Id | Should -Be @('rel-orphan')
            $selection.Skipped[0].Reason | Should -BeExactly 'Der Master liefert beim erneuten Lesen kein einziges Template; eine leere Liste ist keine Grundlage zum Beenden, die Beziehung wird nicht beendet'
        }

        It 'terminates nothing and names the reason for every relationship when the Master cannot be read again' {
            Mock Get-ManagedTemplate { throw (New-TestGraphError -StatusCode 500 -Code 'InternalError' -Message 'Der Dienst ist nicht verfügbar.') }

            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'), (New-Candidate -Id 'rel-2' -PolicyId 'x2'))

            @($selection.Proceed).Count | Should -Be 0
            @($selection.Relationship).Count | Should -Be 0
            $selection.Skipped.Candidate.Id | Should -Be @('rel-1', 'rel-2')
            $selection.Skipped[0].Reason | Should -BeLike 'Die Templates und Beziehungen konnten nach der Bestätigung im Master nicht erneut gelesen werden (*Der Dienst ist nicht verfügbar*); es wird nichts beendet'
            $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
            $warnings.Count | Should -Be 2
            $warnings[0].Message | Should -BeLike "member.example.com: Beziehung rel-1 (policyId 'x1', Template (keines)): Antwort 'rel-1', Ergebnis: übersprungen (Die Templates und Beziehungen konnten nach der Bestätigung*)."
            $warnings[1].Message | Should -BeLike "member.example.com: Beziehung rel-2 (policyId 'x2', Template (keines)): Antwort 'rel-2', Ergebnis: übersprungen (Die Templates und Beziehungen konnten nach der Bestätigung*)."
        }

        It 'terminates nothing and reads nothing when the template prefix of the group is not known' {
            $selection = Invoke-Selection -Confirmed @((New-Candidate -Id 'rel-orphan')) -Prefix ''

            Should -Invoke Get-ManagedTemplate -Times 0 -Exactly
            Should -Invoke Get-GovernanceRelationship -Times 0 -Exactly
            @($selection.Proceed).Count | Should -Be 0
            $selection.Skipped[0].Reason | Should -BeLike '*(das Template-Präfix der Tenant-Gruppe ist nicht bekannt)*'
        }

        It 'keeps the typed answer of a wrapped entry in the log line and passes the entry on unchanged' {
            $script:Fresh = @(
                New-RawRelationship -Id 'rel-orphan' -PolicyId 'deleted-template'
                New-RawRelationship -Id 'rel-empty' -PolicyId 't1-empty' -Version 2
            )
            $script:FreshTemplates = @($script:T0, (New-ManagedTemplate -Name 'Bnk-Tier1-01' -Id 't1-empty' -Version 3 -Roles 1))
            $orphanEntry = [pscustomobject]@{ Candidate = (New-Candidate -Id 'rel-orphan'); Answer = "'rel-orph'"; IsCarrier = $true }
            $emptyEntry = [pscustomobject]@{ Candidate = (New-Candidate -Id 'rel-empty' -PolicyId 't1-empty' -Kind 'Empty' -TemplateName 'Bnk-Tier1-01'); Answer = "'typed-x'" }

            $selection = Invoke-Selection -Confirmed @($orphanEntry, $emptyEntry)

            @($selection.Proceed).Count | Should -Be 1
            $selection.Proceed[0] | Should -Be $orphanEntry
            $selection.Proceed[0].IsCarrier | Should -BeTrue
            $selection.Skipped.Candidate.Id | Should -Be @('rel-empty')
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "member.example.com: Beziehung rel-empty (*): Antwort 'typed-x', Ergebnis: übersprungen (*" }).Count | Should -Be 1
        }
    }

    Context 'Invoke-RelationshipTermination: PATCH, verification and self-lock guard' {
        # Scope, Rolle und Restlaufzeit prüft die Phase BEENDEN vor der ersten Frage (Resolve-TerminationPrerequisite); die
        # Tests dazu stehen im Kontext 'Invoke-TerminationPhase' (prerequisites) und im Kontext der Rolle zum Beenden.
        BeforeEach {
            $script:Fresh = @()
            $script:Patched = [System.Collections.Generic.List[string]]::new()
            $script:PatchFailure = @{}
            $script:VerifyResult = @{}
            $script:MemberSession = New-TerminationSession -WithScope
            Mock Assert-SessionLifetime { [pscustomobject]@{ RemainingMinutes = 50; LimitedBy = 'Token'; LimitUtc = [datetime]::UtcNow.AddMinutes(50) } }
            Mock Get-GovernanceRelationship { @($script:Fresh) }
            Mock Stop-GovernanceRelationship {
                $script:Patched.Add($RelationshipId)

                if ($script:PatchFailure.ContainsKey($RelationshipId)) {
                    throw $script:PatchFailure[$RelationshipId]
                }
            }
            Mock Confirm-RelationshipTerminated {
                $outcome = if ($script:VerifyResult.ContainsKey($RelationshipId)) { $script:VerifyResult[$RelationshipId] } else { $true }

                [pscustomobject]@{ Terminated = $outcome; Status = if ($outcome) { 'terminated' } else { 'active' }; Found = $true }
            }
        }

        It 'terminates a confirmed relationship with one PATCH, verifies it in the Master and logs the call with ID, policyId, template, role and answer' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'deleted-template'))

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1'))

            $result.Terminated.Id | Should -Be @('rel-1')
            @($result.Failed).Count | Should -Be 0
            @($result.Skipped).Count | Should -Be 0
            $script:Patched | Should -Be @('rel-1')
            Should -Invoke Confirm-RelationshipTerminated -Times 1 -Exactly -ParameterFilter { $RelationshipId -eq 'rel-1' -and $MasterTenantId -eq $script:MasterId -and $MemberTenantId -eq $script:MemberId -and $TimeoutSeconds -eq 60 }
            $lines = @($script:Logged | ForEach-Object { $_.Message })
            $lines | Should -Contain "member.example.com: Beende Beziehung rel-1 (policyId 'deleted-template', Template (keines)): PATCH $($script:GraphV1)/directory/tenantGovernance/governanceRelationships/rel-1 mit status = terminated (Rolle: $($script:RaName), Antwort: 'rel-1')."
            $lines | Should -Contain "member.example.com: PATCH für Beziehung rel-1 (policyId 'deleted-template', Template (keines)) gesendet; prüfe im Master, dass die Beziehung nicht mehr aktiv ist."
            $lines | Should -Contain "member.example.com: Beziehung rel-1 (policyId 'deleted-template', Template (keines)): Antwort 'rel-1', Ergebnis: beendet (Status im Master: terminated)."
        }

        It 'marks a refused PATCH as failed with status, error.code and error.message, does not fall back to beta and goes on with the next relationship' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'), (New-RawRelationship -Id 'rel-2' -PolicyId 'x2'))
            $script:PatchFailure['rel-1'] = New-TestGraphError -StatusCode 400 -Code 'Request_BadRequest' -Message 'Die Beziehung kann nicht beendet werden.'

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'), (New-Candidate -Id 'rel-2' -PolicyId 'x2'))

            $result.Terminated.Id | Should -Be @('rel-2')
            $result.Failed.Candidate.Id | Should -Be @('rel-1')
            $result.Failed[0].Reason | Should -BeExactly "PATCH abgelehnt: HTTP 400, error.code='Request_BadRequest', error.message='Die Beziehung kann nicht beendet werden.'"
            $script:Patched | Should -Be @('rel-1', 'rel-2')
            Should -Invoke Confirm-RelationshipTerminated -Times 1 -Exactly -ParameterFilter { $RelationshipId -eq 'rel-2' }
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "member.example.com: Beziehung rel-1 (policyId 'x1', Template (keines)): Antwort 'rel-1', Ergebnis: fehlgeschlagen (kein Rückfall auf beta: PATCH abgelehnt: HTTP 400, error.code='Request_BadRequest'*" }).Count | Should -Be 1
        }

        It 'stops after a failure without an HTTP response (open circuit breaker): no further attempt' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'), (New-RawRelationship -Id 'rel-2' -PolicyId 'x2'))
            $script:PatchFailure['rel-1'] = [System.Management.Automation.ErrorRecord]::new([System.InvalidOperationException]::new('Der Schutzschalter der AzureApiEngine ist geöffnet.'), 'CircuitOpen', [System.Management.Automation.ErrorCategory]::InvalidOperation, $null)

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'), (New-Candidate -Id 'rel-2' -PolicyId 'x2'))

            @($result.Terminated).Count | Should -Be 0
            $result.Failed.Candidate.Id | Should -Be @('rel-1')
            $result.Failed[0].Reason | Should -BeLike 'PATCH nicht abgeschlossen: *Schutzschalter*'
            # Die zweite Beziehung wurde nicht versucht: kein Fehlschlag, sondern übersprungen.
            $result.Skipped.Candidate.Id | Should -Be @('rel-2')
            $result.Skipped[0].Reason | Should -BeLike 'nicht versucht: *keine HTTP-Antwort*'
            $script:Patched | Should -Be @('rel-1')
        }

        It 'marks a relationship as failed when the Master still shows it as active after the timeout' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'))
            $script:VerifyResult['rel-1'] = $false

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1')) -TimeoutSeconds 90

            @($result.Terminated).Count | Should -Be 0
            $result.Failed[0].Reason | Should -BeExactly 'PATCH gesendet, aber die Beziehung ist nach 90 Sekunden im Master noch aktiv (Propagation-Timeout); ob sie beendet wird, ist im Master zu prüfen.'
        }

        It 'does not touch a relationship that is no longer active in the Master, and counts it neither as terminated nor as failed' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1' -Status 'terminated'))

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'))

            @($result.Terminated).Count | Should -Be 0
            @($result.Failed).Count | Should -Be 0
            @($result.Skipped).Count | Should -Be 0
            $result.Gone.Id | Should -Be @('rel-1')
            $script:Patched.Count | Should -Be 0
        }

        It 'does not terminate a relationship that changed since the question (policyId)' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'other-template'))

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'))

            @($result.Terminated).Count | Should -Be 0
            @($result.Failed).Count | Should -Be 0
            $result.Skipped[0].Reason | Should -BeLike 'Die Beziehung hat sich seit der Rückfrage geändert*'
            $script:Patched.Count | Should -Be 0
        }

        It 'terminates one relationship at a time, in the order given, and verifies each one before the next' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'), (New-RawRelationship -Id 'rel-2' -PolicyId 'x2'), (New-RawRelationship -Id 'rel-3' -PolicyId 'x3'))
            $script:Order = [System.Collections.Generic.List[string]]::new()
            Mock Stop-GovernanceRelationship { $script:Order.Add("PATCH $RelationshipId") }
            Mock Confirm-RelationshipTerminated { $script:Order.Add("VERIFY $RelationshipId"); [pscustomobject]@{ Terminated = $true; Status = 'terminated'; Found = $true } }

            $null = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'), (New-Candidate -Id 'rel-2' -PolicyId 'x2'), (New-Candidate -Id 'rel-3' -PolicyId 'x3'))

            $script:Order | Should -Be @('PATCH rel-1', 'VERIFY rel-1', 'PATCH rel-2', 'VERIFY rel-2', 'PATCH rel-3', 'VERIFY rel-3')
        }

        It 'allows one HTTP 403 retry for the PATCH only when the termination role was activated by this run, and resets it afterwards' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'))
            $script:MemberSession.TerminationRoleActivated = $true
            $script:RetryDuringPatch = -1
            Mock Stop-GovernanceRelationship { $script:RetryDuringPatch = $script:MemberSession.ForbiddenRetryRemaining }

            $null = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'))

            $script:RetryDuringPatch | Should -Be 1
            $script:MemberSession.ForbiddenRetryRemaining | Should -Be 0
        }

        It 'allows no 403 retry when the termination role was already active' {
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'x1'))
            $script:RetryDuringPatch = -1
            Mock Stop-GovernanceRelationship { $script:RetryDuringPatch = $script:MemberSession.ForbiddenRetryRemaining }

            $null = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'x1'))

            $script:RetryDuringPatch | Should -Be 0
        }

        Context 'self-lock guard (delegation: the roles come from a relationship)' {
            BeforeEach {
                $script:MemberSession = New-TerminationSession -WithScope -Delegated
            }

            It 'does not terminate the relationship when no remaining active relationship would grant the role in use, and says why' {
                $script:Fresh = @(
                    (New-GrantingRelationship -Id 'rel-carrier' -PolicyId 'gone-1' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-tga-only' -PolicyId 't0' -Role @('TGA'))
                )

                $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-carrier' -PolicyId 'gone-1'))

                @($result.Terminated).Count | Should -Be 0
                @($result.Failed).Count | Should -Be 0
                $result.Skipped[0].Reason | Should -BeExactly "Selbstaussperrung: Nach dem Beenden gewährt keine verbleibende aktive Beziehung (Snapshot) mehr die Rolle '$script:RaName', die dieses Konto über Delegation trägt; 1 aktive Beziehung(en) bleiben. Die Beziehung wird übersprungen."
                $script:Patched.Count | Should -Be 0
            }

            It 'terminates the carrier when another remaining active relationship still grants every role in use' {
                $script:Fresh = @(
                    (New-GrantingRelationship -Id 'rel-carrier' -PolicyId 'gone-1' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-other' -PolicyId 't0' -Role @('TGA', 'RA'))
                )

                $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-carrier' -PolicyId 'gone-1'))

                $result.Terminated.Id | Should -Be @('rel-carrier')
            }

            It 'counts a relationship that was just renewed in this run: it is in the fresh read' {
                $renewed = New-GrantingRelationship -Id 'rel-renewed' -PolicyId 't0' -Role @('TGA', 'RA')
                $script:Fresh = @((New-GrantingRelationship -Id 'rel-carrier' -PolicyId 'gone-1' -Role @('TGA', 'RA')), $renewed)

                $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-carrier' -PolicyId 'gone-1'))

                $result.Terminated.Id | Should -Be @('rel-carrier')
            }

            It 'checks the session role as well: losing Tenant Governance Administrator alone blocks the termination' {
                $script:Fresh = @(
                    (New-GrantingRelationship -Id 'rel-carrier' -PolicyId 'gone-1' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-ra-only' -PolicyId 't0' -Role @('RA'))
                )

                $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-carrier' -PolicyId 'gone-1'))

                @($result.Terminated).Count | Should -Be 0
                $result.Skipped[0].Reason | Should -BeLike "Selbstaussperrung:*Rolle '$script:TgaName'*"
            }

            It 'terminates relationships that grant none of the roles first and the carriers last' {
                $script:Fresh = @(
                    (New-GrantingRelationship -Id 'rel-carrier-1' -PolicyId 'gone-1' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-plain' -PolicyId 'gone-2' -Role @())
                    (New-GrantingRelationship -Id 'rel-carrier-2' -PolicyId 'gone-3' -Role @('RA'))
                    (New-GrantingRelationship -Id 'rel-keeper' -PolicyId 't0' -Role @('TGA', 'RA'))
                )

                $result = Invoke-Termination -Confirmed @(
                    (New-Candidate -Id 'rel-carrier-1' -PolicyId 'gone-1')
                    (New-Candidate -Id 'rel-plain' -PolicyId 'gone-2')
                    (New-Candidate -Id 'rel-carrier-2' -PolicyId 'gone-3')
                )

                $script:Patched | Should -Be @('rel-plain', 'rel-carrier-1', 'rel-carrier-2')
                $result.Terminated.Id | Should -Be @('rel-plain', 'rel-carrier-1', 'rel-carrier-2')
            }

            It 'terminates a carrier only while another one remains: of two confirmed carriers the last one is blocked' {
                $script:Fresh = @(
                    (New-GrantingRelationship -Id 'rel-carrier-1' -PolicyId 'gone-1' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-carrier-2' -PolicyId 'gone-2' -Role @('TGA', 'RA'))
                )

                $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-carrier-1' -PolicyId 'gone-1'), (New-Candidate -Id 'rel-carrier-2' -PolicyId 'gone-2'))

                $result.Terminated.Id | Should -Be @('rel-carrier-1')
                $result.Skipped.Candidate.Id | Should -Be @('rel-carrier-2')
                $result.Skipped[0].Reason | Should -BeLike 'Selbstaussperrung:*0 aktive Beziehung(en) bleiben*'
                $script:Patched | Should -Be @('rel-carrier-1')
            }

            It 'does not count a relationship that was just terminated as remaining' {
                $script:Fresh = @(
                    (New-GrantingRelationship -Id 'rel-a' -PolicyId 'gone-1' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-b' -PolicyId 'gone-2' -Role @('TGA', 'RA'))
                    (New-GrantingRelationship -Id 'rel-keeper' -PolicyId 't0' -Role @('TGA'))
                )

                $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-a' -PolicyId 'gone-1'), (New-Candidate -Id 'rel-b' -PolicyId 'gone-2'))

                $result.Terminated.Id | Should -Be @('rel-a')
                $result.Skipped.Candidate.Id | Should -Be @('rel-b')
            }
        }

        It 'applies no self-lock guard to a role that comes from PIM, not from a relationship' {
            $script:MemberSession = New-TerminationSession -WithScope
            $script:Fresh = @((New-RawRelationship -Id 'rel-1' -PolicyId 'gone-1'))

            $result = Invoke-Termination -Confirmed @((New-Candidate -Id 'rel-1' -PolicyId 'gone-1'))

            $result.Terminated.Id | Should -Be @('rel-1')
        }
    }

    Context 'Get-RelationshipRoleGrant helpers' {
        It 'recognizes a granted role by ID or by display name, ignoring the case' {
            $relationship = New-GrantingRelationship -Id 'rel-1' -Role @('RA')

            (Test-RelationshipGrantsRole -Relationship $relationship -RoleDefinitionId $script:RaId.ToUpperInvariant()) | Should -BeTrue
            (Test-RelationshipGrantsRole -Relationship $relationship -RoleDisplayName $script:RaName.ToUpperInvariant()) | Should -BeTrue
            (Test-RelationshipGrantsRole -Relationship $relationship -RoleDefinitionId $script:TgaId -RoleDisplayName $script:TgaName) | Should -BeFalse
            (Test-RelationshipGrantsRole -Relationship $null -RoleDefinitionId $script:RaId) | Should -BeFalse
        }

        It 'names the roles of the session that come from a relationship, without duplicates' {
            $session = New-TerminationSession -WithScope -Delegated
            $roles = @(Get-DelegatedRoleInUse -Session $session)

            $roles.Name | Should -Be @($script:TgaName, $script:RaName)

            $same = New-TerminationSession -WithScope -Delegated -TerminationRole GA
            $same.RoleName = $script:GaName
            $same.RoleDefinitionId = $script:GaId

            @(Get-DelegatedRoleInUse -Session $same).Count | Should -Be 1
            @(Get-DelegatedRoleInUse -Session (New-TerminationSession -WithScope)).Count | Should -Be 0
        }
    }
}

Describe 'Invoke-HandshakeBatch' {
    BeforeAll {
        # Nur die Kontexte im selben Prozess fangen das Log ab. Ein Mock ersetzt auch Funktionen, die ein aufgerufenes
        # Skript selbst definiert; die Skriptläufe brauchen das echte Write-Log.
        $script:LogMock = {
            $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message })
        }

        # Eine aktive Rolle des Tenants, die in $EndMinutes Minuten endet (vor $StartedMinutes Minuten begann); ersetzt die aktiven Rollen.
        function Set-ExpiringRole {
            param(
                [Parameter(Mandatory)]
                [object] $Tenant,

                [ValidateSet('TGA', 'GA')]
                [string] $Role = 'TGA',

                [double] $EndMinutes = 4,

                [double] $StartedMinutes = 60,

                [string] $AssignmentType = 'Activated'
            )

            $definition = Get-TestRole -Key $Role
            $Tenant.Active.Clear()
            $instanceParameters = @{
                RoleName       = $definition.Name
                RoleId         = $definition.Id
                Start          = [datetime]::UtcNow.AddMinutes(-$StartedMinutes)
                End            = [datetime]::UtcNow.AddMinutes($EndMinutes)
                AssignmentType = $AssignmentType
            }
            $Tenant.Active.Add((New-TestInstance @instanceParameters))
        }
    }

    BeforeEach {
        $script:ActiveSession = $null
        $script:BatchAutoRenew = $false
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        $script:World = New-TestWorld
        $global:HandshakeTest.World = $script:World
        $global:HandshakeTest.LeakedToken = ''
        $script:Master = Add-TestTenant -World $script:World -Kind Master -Fqdn 'master.example.com' -Id $script:MasterId -Active @('TGA')

        # Die Attrappen lesen die Welt aus $global:HandshakeTest, weil sie auch aus einem Skriptlauf heraus aufgerufen werden.
        Mock Start-Sleep { $global:HandshakeTest.World.Sleeps.Add([int] $Seconds) }
        Mock Resolve-AzureTenantId {
            $match = $global:HandshakeTest.World.Tenants | Where-Object { $_.Fqdn -eq $Tenant -or $_.Id -eq $Tenant } | Select-Object -First 1

            if ($null -ne $match) {
                $match.Id
            }
        }
        Mock New-AzureApiEngine { $global:HandshakeTest.World.Engine }
        Mock Start-AzureApiEngine {}
        Mock Stop-AzureApiEngine {}
        Mock Remove-AzureApiEngine {}
        Mock Connect-AzureApiEngine {
            $world = $global:HandshakeTest.World
            $tenant = $world.Tenants | Where-Object { $_.Id -eq $TenantId } | Select-Object -First 1
            $world.Connects.Add([string] $TenantId)
            $world.Events.Add("CONNECT $($tenant.Kind)")

            if ($tenant.SignIn -eq 'Cancel') {
                throw 'authentication_canceled: user canceled authentication'
            }

            if ($tenant.SignIn -eq 'LeakToken') {
                throw "Anmeldung abgelehnt: Bearer $($global:HandshakeTest.LeakedToken) und $($global:HandshakeTest.LeakedToken)"
            }

            if ($tenant.SignIn -ne 'NoToken') {
                $entry = New-WorldToken -Tenant $tenant
                $Engine.Msal.Cache[$TenantId] = $entry
                $Engine.Tokens[$entry.TenantId] = $entry
            }

            [pscustomobject]@{ EffectiveTenant = $TenantId; Account = $tenant.Account; ExpiresAt = [datetimeoffset]::UtcNow.AddHours(1) }
        }
        Mock Invoke-AzureApiRequest { Get-WorldResponse -World $global:HandshakeTest.World -Method $Method -Url $Url -TenantId $TenantId -Body $Body }
    }

    Context 'onboarding' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'signs in, activates the Member role, sends the invitation and has the Master confirm it' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results.Count | Should -Be 1
            $results[0].Member | Should -Be 'member1.example.com'
            $results[0].Status | Should -Be 'Invited'
            $results[0].Mode | Should -Be 'onboarding'
            $results[0].InvitationId | Should -Match '^inv-'
            $results[0].InvitationReused | Should -BeFalse
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].RoleActivated | Should -BeTrue
            $results[0].DurationSeconds | Should -BeGreaterOrEqual 0
            $results[0].Message | Should -Be 'Einladung im Master bestätigt; ohne -ConfigurationPath entfällt Phase 2 (Request und Annahme).'
            Should -Invoke Resolve-AzureTenantId -Times 2 -Exactly
        }

        It 'starts the engine once and stops and removes it at the end' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com') | Out-Null

            Should -Invoke New-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Start-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'processes Member002 then Member001 without carrying account or role state across tenant IDs' {
            $member2 = Add-TestTenant -World $script:World -Kind Member -Fqdn 'm365x61557987.onmicrosoft.com' -Id '0abf2c12-afae-4eec-928f-c24449740bc5' -Active @('TGA') -Option @{
                Account = 'AdeleV@M365x61557987.OnMicrosoft.com'
            }
            $member1 = Add-TestTenant -World $script:World -Kind Member -Fqdn 'm365b494960.onmicrosoft.com' -Id '71eb790d-02b5-42d7-9f96-56bce0ba5f49' -Active @('TGA') -Option @{
                Account = 'AlexW@m365b494960.onmicrosoft.com'
            }

            $results = Invoke-TestBatch -Member @($member2.Fqdn, $member1.Fqdn)

            @($results | ForEach-Object { $_.Member }) |
                Should -Be @($member2.Fqdn, $member1.Fqdn)
            @($results | ForEach-Object { $_.Status }) | Should -Be @('Invited', 'Invited')
            @($results | ForEach-Object { $_.RoleUsed }) | Should -Be @($script:TgaName, $script:TgaName)
            @($script:World.Engine.Msal.Calls | Where-Object { $_.TenantId -eq $member2.Id } | ForEach-Object { $_.LoginHint }) |
                Should -Be @($member2.Account)
            @($script:World.Engine.Msal.Calls | Where-Object { $_.TenantId -eq $member1.Id } | ForEach-Object { $_.LoginHint }) |
                Should -Be @($member1.Account)
            @($script:World.Engine.Msal.Calls | Where-Object {
                    $_.TenantId -eq $member1.Id -and $_.LoginHint -eq $member2.Account
                }).Count | Should -Be 0
            $script:World.Engine.Tokens.ContainsKey($member2.Id) | Should -BeTrue
            $script:World.Engine.Tokens.ContainsKey($member1.Id) | Should -BeTrue
            $script:World.Engine.Tokens[$member2.Id].TenantId | Should -BeExactly $member2.Id
            $script:World.Engine.Tokens[$member1.Id].TenantId | Should -BeExactly $member1.Id
            Should -Invoke Connect-AzureApiEngine -Times 1 -Exactly -ParameterFilter {
                $TenantId -eq $member1.Id -and -not $PSBoundParameters.ContainsKey('LoginHint') -and $ForceAccountSelection
            }
            Should -Invoke Connect-AzureApiEngine -Times 1 -Exactly -ParameterFilter {
                $TenantId -eq $member2.Id -and -not $PSBoundParameters.ContainsKey('LoginHint') -and $ForceAccountSelection
            }
        }

        It 'reads the Master first (mode and invitation setting) and only then signs in to the Member' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com') | Out-Null

            $memberConnect = @(Find-WorldEvent -World $script:World -Like 'CONNECT Member')
            $relationships = @(Find-WorldEvent -World $script:World -Like 'GET Master */governanceRelationships')
            $settings = @(Find-WorldEvent -World $script:World -Like 'GET Master */settings')

            $script:World.Events[0] | Should -Be 'CONNECT Master'
            $memberConnect.Count | Should -Be 1
            $relationships.Count | Should -Be 1
            # Eine Leseprobe der Rolle und die Einstellung für Einladungen, die erst nach dem Modus gelesen wird.
            $settings.Count | Should -Be 2
            $relationships[0] | Should -BeLessThan $memberConnect[0]
            $settings[1] | Should -BeGreaterThan $relationships[0]
            $settings[1] | Should -BeLessThan $memberConnect[0]
        }

        It 'does not use the invitation endpoint as a PIM preflight and uses the refreshed token for the real operation' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com') | Out-Null

            $activation = @(Find-WorldEvent -World $script:World -Like 'POST Member */roleAssignmentScheduleRequests')
            $secondSignIn = @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member')
            $reads = @(Find-WorldEvent -World $script:World -Like 'GET Member */tenantGovernance/*')

            $activation.Count | Should -Be 1
            @($reads | Where-Object { $_ -lt $activation[0] }).Count | Should -Be 0
            $secondSignIn.Count | Should -Be 1
            @($reads | Where-Object { $_ -gt $secondSignIn[0] }).Count | Should -BeGreaterThan 0
            @($reads | Where-Object {
                    $_ -gt $secondSignIn[0] -and
                    $script:World.Events[$_] -like 'GET Member */governanceInvitations*'
                }).Count | Should -BeGreaterThan 0
        }

        It 'signs in once to the Master and twice to a Member whose role it activates' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')

            Invoke-TestBatch -Member @('member1.example.com') | Out-Null

            $script:World.Connects | Should -Be @($script:MasterId, $member.Id)
            @($script:World.Engine.Msal.Calls | Where-Object { -not $_.Cached }).Count | Should -Be 1
            $script:World.Engine.Stored.Count | Should -Be 1
            $script:World.Engine.Stored[0].TenantId | Should -Be $member.Id
            $script:World.Engine.Stored[0].Scope | Should -Be 'https://graph.microsoft.com/.default'
        }

        It 'activates an eligible Master role with a second sign-in and leaves an active Member role alone' {
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleActivated | Should -BeFalse
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Master').Count | Should -Be 1
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests').Kind | Should -Be @('Master')
            $script:World.Engine.Stored.TenantId | Should -Be @($script:MasterId)
        }

        It 'sends every call to the tenant of its own session' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')

            Invoke-TestBatch -Member @('member1.example.com') | Out-Null

            @(Get-WorldCall -World $script:World -Path '*/governanceRelationships' | Where-Object { $_.Kind -ne 'Master' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Path '*/settings' | Where-Object { $_.Kind -ne 'Master' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -notin @($script:MasterId, $member.Id) }).Count | Should -Be 0

            $invitationPosts = Get-WorldCall -World $script:World -Method POST -Path '*/governanceInvitations'
            $invitationPosts.Count | Should -Be 1
            $invitationPosts[0].Kind | Should -Be 'Member'
            $invitationPosts[0].TenantId | Should -Be $member.Id
            ($invitationPosts[0].Body | ConvertFrom-Json).governingTenantId | Should -Be $script:MasterId

            # Die Bestätigung ist der letzte Aufruf und liest im Master.
            $script:World.Events[$script:World.Events.Count - 1] | Should -Be 'GET Master /directory/tenantGovernance/governanceInvitations'
        }

        It 'waits for the invitation in the Master with the backoff 2, 4' {
            $script:Master.PropagationReads = 2
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $script:World.Sleeps | Should -Be @(2, 4)
        }

        It 'fails the Member when the invitation does not become visible in the Master' {
            Mock Confirm-GovernanceInvitation { $null }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option @{ TimeoutMinutes = 1 }

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Be 'Propagation-Timeout: Die Einladung ist nach 60 Sekunden im Master nicht sichtbar. Es wird kein Request erzeugt.'
            Should -Invoke Confirm-GovernanceInvitation -Times 1 -Exactly -ParameterFilter { $TimeoutSeconds -eq 60 }
        }

        It 'reports a Member that uses the Global Administrator with a warning' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('GA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleUsed | Should -Be $script:GaName
            $results[0].RoleActivated | Should -BeFalse
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Rückfall auf 'Global Administrator'*member1.example.com*" }).Count | Should -Be 1
        }

        It 'logs the mode of every Member and one summary' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com') | Out-Null

            @($script:Logged | Where-Object { $_.Message -like 'member1.example.com: Tenant-ID *, Modus onboarding.' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -eq 'Phase 1 abgeschlossen: 1 Invited. Phase 2 (Request und Annahme) entfällt ohne -ConfigurationPath.' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -in @('WARN', 'ERROR') }).Count | Should -Be 0
        }

        It 'works through a stale token: the role is active but missing in the held token' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ StaleFirstToken = $true }

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleActivated | Should -BeFalse
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 1
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 0
            $script:World.Engine.Stored.TenantId | Should -Be @($member.Id)
        }
    }

    Context 'reconciliation' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'confirms sign-in and role, sends no invitation and does not read the invitation setting' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestRelationship -Master $script:Master -Member $member

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Ready'
            $results[0].Mode | Should -Be 'reconciliation'
            $results[0].InvitationId | Should -Be ''
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].Message | Should -Match 'keine Einladung nötig'
            @(Get-WorldCall -World $script:World -Method POST).Count | Should -Be 0
            # Nur die Leseprobe der Rolle liest die Einstellungen; die Einstellung für Einladungen bleibt ungelesen.
            @(Find-WorldEvent -World $script:World -Like 'GET Master */settings').Count | Should -Be 1
            @(Get-WorldCall -World $script:World -Kind Master -Path '*/governanceInvitations').Count | Should -Be 0
        }

        It 'treats any active relationship as reconciliation, also one that is not managed' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestRelationship -Master $script:Master -Member $member
            $script:Master.Relationships[0].createdType = 'addOnTenant'

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Ready'
            $results[0].Mode | Should -Be 'reconciliation'
        }

        It 'reads the invitation setting once for a mixed run and keeps the order of the Members' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestRelationship -Master $script:Master -Member $first
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Member | Should -Be @('member1.example.com', 'member2.example.com')
            $results.Status | Should -Be @('Ready', 'Invited')
            @(Find-WorldEvent -World $script:World -Like 'GET Master */settings').Count | Should -Be 2
        }
    }

    Context 'existing invitation' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'reuses a valid invitation and sends nothing' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestInvitation -Master $script:Master -Member $member -Id 'existing-1' | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].InvitationId | Should -Be 'existing-1'
            $results[0].InvitationReused | Should -BeTrue
            @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceInvitations').Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like '*besteht bereits und wird wiederverwendet: existing-1' }).Count | Should -Be 1
        }

        It 'does not reuse an expired invitation and sends a new one' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestInvitation -Master $script:Master -Member $member -Id 'expired-1' -ExpiresInDays -1 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].InvitationId | Should -Match '^inv-'
            $results[0].InvitationReused | Should -BeFalse
            @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceInvitations').Count | Should -Be 1
        }

        It 'takes the invitation with the latest expiry when several are valid' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestInvitation -Master $script:Master -Member $member -Id 'soon' -ExpiresInDays 1 | Out-Null
            Add-TestInvitation -Master $script:Master -Member $member -Id 'later' -ExpiresInDays 6 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].InvitationId | Should -Be 'later'
        }
    }

    Context 'a Member that fails does not stop the batch' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'continues with the next Member after a sign-in that was cancelled' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ SignIn = 'Cancel' }
            $second = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Eligible @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Count | Should -Be 2
            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match 'nicht abgeschlossen.*authentication_canceled'
            $results[1].Status | Should -Be 'Invited'
            $script:World.Connects | Should -Be @($script:MasterId, $first.Id, $second.Id)
            Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'fails a Member that holds neither role and names account, tenant and both roles' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match 'admin@member1\.example\.com'
            $results[0].Message | Should -Match 'member1\.example\.com'
            $results[0].Message | Should -Match 'Tenant Governance Administrator'
            $results[0].Message | Should -Match 'Global Administrator'
            $results[0].RoleUsed | Should -Be ''
        }

        It 'fails a Member whose second sign-in is with another account, keeps the activation in the result and stores no token' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ SecondSignIn = 'OtherAccount' }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "als 'other@member1\.example\.com'.*dasselbe Konto 'admin@member1\.example\.com'"
            $results[0].RoleActivated | Should -BeTrue
            $results[0].RoleUsed | Should -Be $script:TgaName
            @($script:World.Engine.Stored | Where-Object { $_.TenantId -eq $first.Id }).Count | Should -Be 0
        }

        It 'fails a Member whose role is still missing after the second sign-in' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ SecondSignIn = 'NoRole' } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match "'Tenant Governance Administrator' fehlt auch nach der zweiten Anmeldung"
            $script:World.Engine.Stored.Count | Should -Be 0
        }

        It 'fails a Member whose token has too little lifetime left' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ TokenMinutes = 10 } | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "Restlaufzeit.*Member 'member1\.example\.com'.*mindestens 15"
        }

        It 'fails a Member whose activation waits for an approval' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ PendingApproval = $true } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match 'Genehmigung.*PendingApproval'
            $results[0].RoleActivated | Should -BeFalse
        }

        It 'fails a Member when the circuit breaker of the engine is open, without a retry, and goes on' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestFailure -Tenant $first -Pattern '/tenantGovernance/' -Status 0
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "Schutzschalter.*'member1\.example\.com'.*kein erneuter Versuch"
            @(Get-WorldCall -World $script:World -Kind Member | Where-Object { $_.TenantId -eq $first.Id -and $_.Path -like '*/tenantGovernance/*' }).Count | Should -Be 1
            $script:World.Sleeps.Count | Should -Be 0
        }

        It 'fails every Member of a run whose relationship reads hit an open circuit breaker in the Master' {
            Add-TestFailure -Tenant $script:Master -Pattern '/governanceRelationships' -Status 0
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Failed')
            $results[0].Message | Should -Match 'Beziehungen konnten im Master nicht gelesen werden.*Schutzschalter'
            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'fails a Member whose tenant ID cannot be resolved without signing in, and a Member that is the Master' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('unknown.example.com', $script:MasterId, 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Failed', 'Invited')
            $results[0].Message | Should -Match "Tenant-ID zu 'unknown\.example\.com' konnte nicht ermittelt werden"
            $results[1].Message | Should -Match 'entspricht dem Master-Tenant'
            $script:World.Connects.Count | Should -Be 2
        }

        It 'fails only the Member that read a relationship with an error' {
            Add-TestFailure -Tenant $script:Master -Pattern '/governanceRelationships' -Status 500 -Times 1
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Mode | Should -Be ''
            $script:World.Connects.Count | Should -Be 2
        }

        It 'turns an unexpected exception of the Member workflow into Failed and goes on' {
            Mock Invoke-MemberWorkflow { throw 'unerwarteter Fehler' }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Failed')
            $results[1].Message | Should -Be 'unerwarteter Fehler'
            Should -Invoke Invoke-MemberWorkflow -Times 2 -Exactly
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'fails a Member whose sign-in ends in the Master tenant and signs in to the next Member' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ SignIn = 'MasterTenant' } | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "Anmeldung erfolgte im Master-Tenant $script:MasterId; erwartet wird der Member-Tenant member1\.example\.com"
        }

        It 'fails a Member whose token lacks required scopes and names tenant, account and scope' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ Scopes = [string[]] @('User.Read') } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match "Voraussetzung nicht erfüllt.*'member1\.example\.com'.*'admin@member1\.example\.com'.*TenantGovernance-Invitation\.ReadWrite\.All"
        }

        It 'lists the failed Members again at the end of the run' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ SignIn = 'Cancel' } | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com') | Out-Null

            @($script:Logged | Where-Object { $_.Message -eq 'Phase 1 abgeschlossen: 1 Failed, 1 Invited. Phase 2 (Request und Annahme) entfällt ohne -ConfigurationPath.' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like 'Fehlgeschlagen: member1.example.com: *' }).Count | Should -Be 1
        }
    }

    Context 'a Master failure aborts before the first Member' {
        BeforeEach {
            Mock Write-Log $script:LogMock
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
        }

        It 'stops when the Master sign-in is cancelled and signs in to no Member' {
            $script:Master.SignIn = 'Cancel'

            { Invoke-TestBatch -Member @('member1.example.com') } |
                Should -Throw -ExpectedMessage "*vor dem ersten Member abgebrochen*Master 'master.example.com'*nicht abgeschlossen*"

            $script:World.Connects | Should -Be @($script:MasterId)
            Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq 'ERROR' -and $Message -like 'Master master.example.com: *' }
        }

        It 'stops when the Master holds neither role' {
            Set-TestRoles -Tenant $script:Master

            { Invoke-TestBatch -Member @('member1.example.com') } |
                Should -Throw -ExpectedMessage '*admin@master.example.com*master.example.com*Tenant Governance Administrator*Global Administrator*'

            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'stops when the Master token lacks required scopes' {
            $script:Master.Scopes = [string[]] @('User.Read')

            { Invoke-TestBatch -Member @('member1.example.com') } |
                Should -Throw -ExpectedMessage '*Voraussetzung nicht erfüllt*master.example.com*TenantGovernance-*'

            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'stops when the Master sign-in ends in another tenant' {
            $script:Master.SignIn = 'OtherTenant'

            { Invoke-TestBatch -Member @('member1.example.com') } | Should -Throw -ExpectedMessage '*erwartet wird master.example.com*'

            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'stops when the Master second sign-in is with another account' {
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            $script:Master.SecondSignIn = 'OtherAccount'

            { Invoke-TestBatch -Member @('member1.example.com') } | Should -Throw -ExpectedMessage '*dasselbe Konto*'

            $script:World.Connects | Should -Be @($script:MasterId)
            $script:World.Engine.Stored.Count | Should -Be 0
        }

        It 'stops when the Master token has too little lifetime left' {
            $script:Master.TokenMinutes = 10

            { Invoke-TestBatch -Member @('member1.example.com') } | Should -Throw -ExpectedMessage "*Restlaufzeit*Master 'master.example.com'*mindestens 15*"

            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'stops when the Master role waits for an approval' {
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            $script:Master.PendingApproval = $true

            { Invoke-TestBatch -Member @('member1.example.com') } | Should -Throw -ExpectedMessage '*Genehmigung*'

            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'stops before the first Member sign-in when invitations are disabled in the Master' {
            $script:Master.CanReceiveInvitations = $false

            { Invoke-TestBatch -Member @('member1.example.com') } |
                Should -Throw -ExpectedMessage '*vor dem ersten Member abgebrochen*canReceiveInvitations = false*'

            $script:World.Connects | Should -Be @($script:MasterId)
            @(Find-WorldEvent -World $script:World -Like 'GET Master */settings').Count | Should -Be 2
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'does not need the invitation setting when every Member is in reconciliation' {
            $script:Master.CanReceiveInvitations = $false
            Add-TestRelationship -Master $script:Master -Member ($script:World.Tenants | Where-Object { $_.Fqdn -eq 'member1.example.com' })

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Ready'
        }

        It 'stops before the engine is created when the Master tenant ID cannot be resolved' {
            { Invoke-HandshakeBatch -GoverningTenantFqdn 'unknown.example.com' -GovernedTenantFqdn @('member1.example.com') } |
                Should -Throw -ExpectedMessage "*Tenant-ID des Masters 'unknown.example.com' konnte nicht ermittelt werden*"

            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 0 -Exactly
        }

        It 'releases the engine when it cannot be started' {
            Mock Start-AzureApiEngine { throw 'Start fehlgeschlagen' }

            { Invoke-TestBatch -Member @('member1.example.com') } | Should -Throw -ExpectedMessage 'Start fehlgeschlagen'

            Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 0 -Exactly
        }
    }

    Context '-WhatIf: sign-in and reads only' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'plans a Member whose role is only eligible and writes nothing' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Planned'
            $results[0].Mode | Should -Be 'onboarding'
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].RoleActivated | Should -BeFalse
            $results[0].InvitationId | Should -Be ''
            $results[0].Message | Should -Match "WhatIf \(Modus onboarding\).*'Tenant Governance Administrator'.*würde ohne eigene Dauer \(der Tenant legt sie fest\) aktiviert"
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $script:World.Connects | Should -Be @($script:MasterId, $member.Id)
            $script:World.Engine.Stored.Count | Should -Be 0
        }

        It 'still starts, stops and removes the engine and signs in' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com') -PlanOnly | Out-Null

            Should -Invoke New-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Start-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 2 -Exactly
        }

        It 'plans the invitation of an active Member when none exists and sends nothing' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Planned'
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].Message | Should -Match 'keine gültige Einladung.*würde gesendet'
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'confirms an existing invitation with reads only' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestInvitation -Master $script:Master -Member $member -Id 'existing-1' | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Invited'
            $results[0].InvitationReused | Should -BeTrue
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'keeps a Member in reconciliation Ready' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestRelationship -Master $script:Master -Member $member

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Ready'
        }

        It 'plans a Member in reconciliation whose role is only eligible and names what would follow' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('GA')
            Add-TestRelationship -Master $script:Master -Member $member

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Planned'
            $results[0].Mode | Should -Be 'reconciliation'
            $results[0].RoleUsed | Should -Be $script:GaName
            $results[0].Message | Should -Match "WhatIf \(Modus reconciliation\).*'Global Administrator'.*Danach würde die Anmeldung bestätigt"
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'does the second sign-in for a stale token and sends no write' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ StaleFirstToken = $true }
            Add-TestRelationship -Master $script:Master -Member $member

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Ready'
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 1
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'plans every Member and signs in to none when the Master role is only eligible' {
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'unknown.example.com') -PlanOnly

            $results.Status | Should -Be @('Planned', 'Failed')
            $results[0].Message | Should -Match "WhatIf.*Rolle 'Tenant Governance Administrator' im Master.*würde ohne eigene Dauer \(der Tenant legt sie fest\) aktiviert.*nicht angemeldet"
            $results[1].Message | Should -Match 'konnte nicht ermittelt werden'
            $script:World.Connects | Should -Be @($script:MasterId)
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like '* /directory/tenantGovernance/governanceRelationships').Count | Should -Be 0
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'mentions in the log that nothing was changed' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            Invoke-TestBatch -Member @('member1.example.com') -PlanOnly | Out-Null

            @($script:Logged | Where-Object { $_.Message -like 'WhatIf: Es wurden nur Anmeldungen und lesende Aufrufe ausgeführt*' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -eq 'Phase 1 abgeschlossen: 1 Planned. Phase 2 (Request und Annahme) entfällt ohne -ConfigurationPath.' }).Count | Should -Be 1
        }
    }

    Context 'template discovery (Phase 2, read only)' {
        BeforeEach {
            Mock Write-Log $script:LogMock

            foreach ($template in @(
                    New-RawTemplate -Name 'Bnk-Tier0-01' -Version '3' -Roles 2 -Applications 1
                    New-RawTemplate -Name 'Bnk-Tier1-02' -Version '5' -Roles 1
                    New-RawTemplate -Name 'Atr-Tier0-01' -Roles 1
                    New-RawTemplate -Name 'Rss-Tier0-01' -Roles 3
                    New-RawTemplate -Name 'default' -Id 'default'
                )) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $groups = @{
                tenantGroupBank     = @('member1.example.com', 'member2.example.com')
                tenantGroupInhouse  = @('member3.example.com')
                tenantGroupResource = @('member4.example.com')
            }
            $script:Configuration = New-TestConfiguration -Master 'master.example.com' -Group $groups
            $script:ConfigurationOption = @{ ConfigurationPath = $script:Configuration }
        }

        It 'reads no template without -ConfigurationPath, says why and leaves Templates empty' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            @($results[0].Templates).Count | Should -Be 0
            $results[0].TemplateCount | Should -Be 0
            @(Get-WorldCall -World $script:World -Path '*/governancePolicyTemplates').Count | Should -Be 0
            $reason = @($script:Logged | Where-Object { $_.Message -like 'Phase 2 (Template-Ermittlung) entfällt in diesem Lauf: Ohne -ConfigurationPath*' })
            $reason.Count | Should -Be 1
            $reason[0].Level | Should -Be 'INFO'
            @($script:Logged | Where-Object { $_.Level -in @('WARN', 'ERROR') }).Count | Should -Be 0
        }

        It 'puts the templates into the result of an onboarding Member and reads them after the mode and before the Member sign-in' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:ConfigurationOption

            $results[0].Status | Should -Be 'Ready'
            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[0].Templates.Version | Should -Be @(3, 5)
            $results[0].Templates.RoleCount | Should -Be @(2, 1)
            $results[0].Templates.ApplicationCount | Should -Be @(1, 0)
            $results[0].TemplateCount | Should -Be 2

            $relationships = @(Find-WorldEvent -World $script:World -Like 'GET Master */governanceRelationships')
            $settings = @(Find-WorldEvent -World $script:World -Like 'GET Master */settings')
            $templateReads = @(Find-WorldEvent -World $script:World -Like 'GET Master */governancePolicyTemplates')
            $memberConnect = @(Find-WorldEvent -World $script:World -Like 'CONNECT Member')

            $templateReads.Count | Should -Be 1
            $templateReads[0] | Should -BeGreaterThan $relationships[0]
            $templateReads[0] | Should -BeGreaterThan $settings[1]
            $templateReads[0] | Should -BeLessThan $memberConnect[0]
        }

        It 'uses the same discovery in reconciliation mode and writes nothing when every relationship is current' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')

            foreach ($template in @($script:Master.PolicyTemplates | Where-Object { $_.displayName -like 'Bnk-*' })) {
                Add-TestRelationship -Master $script:Master -Member $member -PolicyId $template.id -Version ([int] $template.version) | Out-Null
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:ConfigurationOption

            $results[0].Status | Should -Be 'Ready'
            $results[0].Mode | Should -Be 'reconciliation'
            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[0].Current | Should -Be 2
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Method GET -Path '*/governancePolicyTemplates').Count | Should -Be 1
        }

        It 'does the same under -WhatIf, signs in, and writes nothing' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly -Option $script:ConfigurationOption

            $results[0].Status | Should -Be 'Planned'
            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[0].TemplateCount | Should -Be 2
            $script:World.Connects | Should -Be @($script:MasterId, $member.Id)
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Path '*/governancePolicyTemplates').Count | Should -Be 1
        }

        It 'reads the templates once per group and gives every Member those of its group' {
            foreach ($number in 1..4) {
                Add-TestTenant -World $script:World -Kind Member -Fqdn "member$number.example.com" -Id (New-TestMemberId $number) -Active @('TGA') | Out-Null
            }

            $members = @(1..4 | ForEach-Object { "member$_.example.com" })
            $results = Invoke-TestBatch -Member $members -Option $script:ConfigurationOption

            $results.Status | Should -Be @('Ready', 'Ready', 'Ready', 'Ready')
            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[1].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[2].Templates.DisplayName | Should -Be @('Atr-Tier0-01')
            $results[3].Templates.DisplayName | Should -Be @('Rss-Tier0-01')
            @(Get-WorldCall -World $script:World -Path '*/governancePolicyTemplates').Count | Should -Be 3
        }

        It 'combines the pages when the Master returns the list in several pages' {
            $script:Master.PolicyTemplates.Clear()

            foreach ($name in 'Atr-Tier0-01', 'Rss-Tier0-01', 'Bnk-Tier0-01', 'Bnk-Legacy', 'Bnk-Tier1-02') {
                $script:Master.PolicyTemplates.Add((New-RawTemplate -Name $name))
            }

            $script:Master.PolicyTemplatePageSize = 2
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:ConfigurationOption

            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            @(Get-WorldCall -World $script:World -Path '*/governancePolicyTemplates').Count | Should -Be 3
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like 'Nicht verwaltet*Bnk-Legacy*' }).Count | Should -Be 1
        }

        It 'fails a Member whose group has no managed templates before its sign-in and goes on with the next Member' {
            $null = $script:Master.PolicyTemplates.RemoveAll([Predicate[object]] { param($template) $template.displayName -like 'Atr-*' })
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member3.example.com' -Id (New-TestMemberId 3) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            $message = 'Für die Tenant-Gruppe tenantGroupInhouse (Präfix Atr) wurden keine Templates gefunden. Zuerst New-GovernancePolicyTemplate.ps1 ausführen.'

            $results = Invoke-TestBatch -Member @('member3.example.com', 'member1.example.com') -Option $script:ConfigurationOption

            $results.Status | Should -Be @('Failed', 'Ready')
            $results[0].Message | Should -BeExactly $message
            $results[0].Mode | Should -Be 'onboarding'
            @($results[0].Templates).Count | Should -Be 0
            $results[0].TemplateCount | Should -Be 0
            $script:World.Connects | Should -Be @($script:MasterId, (New-TestMemberId 1))
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "Fehlgeschlagen: member3.example.com: $message" }).Count | Should -Be 1
        }

        It 'fails a Member that is in two groups or in none before its sign-in and goes on: <Case>' -ForEach @(
            @{ Case = 'two groups'; Pattern = "*'member1.example.com' steht in mehreren Tenant-Gruppen (tenantGroupBank, tenantGroupInhouse)*"; Bank = @('member1.example.com', 'member2.example.com'); Inhouse = @('member1.example.com') }
            @{ Case = 'no group'; Pattern = "*'member1.example.com' steht in keiner Tenant-Gruppe (tenantGroupBank, tenantGroupInhouse, tenantGroupResource)*"; Bank = @('member2.example.com'); Inhouse = @() }
        ) {
            $groups = @{ tenantGroupBank = $Bank; tenantGroupInhouse = $Inhouse }
            $path = New-TestConfiguration -Master 'master.example.com' -Group $groups
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com') -Option @{ ConfigurationPath = $path }

            $results.Status | Should -Be @('Failed', 'Ready')
            $results[0].Message | Should -BeLike $Pattern
            $results[0].Message | Should -BeLike '*nicht geraten*'
            @($results[0].Templates).Count | Should -Be 0
            $script:World.Connects | Should -Be @($script:MasterId, (New-TestMemberId 2))
        }

        It 'stops before anything is resolved or signed in when governanceTenantPrimaryDomain belongs to another Master' {
            $path = New-TestConfiguration -Master 'other.example.com' -Group @{ tenantGroupBank = @('member1.example.com') }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            { Invoke-TestBatch -Member @('member1.example.com') -Option @{ ConfigurationPath = $path } } |
                Should -Throw -ExpectedMessage "*gehört zum Master 'other.example.com', nicht zu 'master.example.com'*"

            Should -Invoke Resolve-AzureTenantId -Times 0 -Exactly
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 0 -Exactly
            $script:World.Calls.Count | Should -Be 0
        }

        It 'plans a Member without a Master read under -WhatIf when the Master role is only eligible, and fails a Member without a group' {
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member5.example.com' -Id (New-TestMemberId 5) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member5.example.com') -PlanOnly -Option $script:ConfigurationOption

            $results.Status | Should -Be @('Planned', 'Failed')
            $results[1].Message | Should -BeLike "*'member5.example.com' steht in keiner Tenant-Gruppe*"
            $script:World.Connects | Should -Be @($script:MasterId)
            @(Get-WorldCall -World $script:World -Path '*/governancePolicyTemplates').Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like 'WhatIf: Aus demselben Grund entfällt die Template-Ermittlung im Master*' }).Count | Should -Be 1
        }

        It 'aborts before the first Member sign-in when the template list cannot be read and keeps the token out of the message' {
            $token = New-SignInToken
            Add-TestFailure -Tenant $script:Master -Pattern 'governancePolicyTemplates' -Status 500 -Message "Serverfehler mit Bearer $token"
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            $failure = $null

            try {
                Invoke-TestBatch -Member @('member1.example.com') -Option $script:ConfigurationOption
            }
            catch {
                $failure = $_.Exception.Message
            }

            $failure | Should -Match "vor dem ersten Member abgebrochen\. Master 'master\.example\.com': Die Templates konnten nicht gelesen werden: "
            $failure | Should -Match 'Serverfehler mit Bearer <redacted>'
            $failure | Should -Not -Match 'eyJ'
            $script:World.Connects | Should -Be @($script:MasterId)
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' -and $_.Message -like "Master master.example.com: Die Template-Ermittlung ist fehlgeschlagen: *" }).Count | Should -Be 1
        }

        It 'keeps the discovered templates in the result of a Member whose sign-in fails' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ SignIn = 'Cancel' } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:ConfigurationOption

            $results[0].Status | Should -Be 'Failed'
            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[0].TemplateCount | Should -Be 2
        }
    }

    Context 'requests, acceptance and verification (Phase 2)' {
        BeforeAll {
            function Get-Posts {
                return , @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceRequests')
            }

            function Get-Patches {
                return , @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRequests/*')
            }

            function Get-Warnings {
                return , @($script:Logged | Where-Object { $_.Level -eq 'WARN' })
            }

            function Get-WriteCalls {
                return , @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' })
            }

            function Get-Counts {
                param([object] $Result)

                return @($Result.Created, $Result.Renewed, $Result.Current, $Result.Pending, $Result.Orphans, $Result.Empty)
            }
        }

        BeforeEach {
            Mock Write-Log $script:LogMock
            $script:Bank0 = New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 2 -Applications 1
            $script:Bank1 = New-RawTemplate -Name 'Bnk-Tier1-01' -Id 'tpl-b1' -Version '5' -Roles 1

            foreach ($template in @($script:Bank0, $script:Bank1, (New-RawTemplate -Name 'Atr-Tier0-01' -Id 'tpl-a0' -Version '2' -Roles 1), (New-RawTemplate -Name 'default' -Id 'default'))) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $groups = @{
                tenantGroupBank    = @('member1.example.com', 'member2.example.com')
                tenantGroupInhouse = @('member3.example.com')
            }
            $script:Option = @{ ConfigurationPath = (New-TestConfiguration -Master 'master.example.com' -Group $groups) }
            $script:Member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
        }

        It 'creates a request for every Missing template in the Master, accepts it in the Member and verifies the active relationship' {
            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Mode | Should -Be 'onboarding'
            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
            $results[0].Message | Should -Be 'Phase 2 abgeschlossen: Created 2, Renewed 0, Current 0, Pending 0, Orphans 0, Empty 0.'

            $posts = Get-Posts
            $posts.Count | Should -Be 2
            $posts.Kind | Should -Be @('Master', 'Master')
            $posts.TenantId | Should -Be @($script:MasterId, $script:MasterId)
            $posts.Api | Should -Be @('v1.0', 'v1.0')
            $bodies = @($posts | ForEach-Object { $_.Body | ConvertFrom-Json })
            $bodies.governedTenantId | Should -Be @($script:Member.Id, $script:Member.Id)
            $bodies[0].'tenantGovernancePolicyTemplate@odata.bind' | Should -Be 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates/tpl-b0'
            $bodies[1].'tenantGovernancePolicyTemplate@odata.bind' | Should -Be 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates/tpl-b1'

            $patches = Get-Patches
            $patches.Count | Should -Be 2
            $patches.Kind | Should -Be @('Member', 'Member')
            $patches.TenantId | Should -Be @($script:Member.Id, $script:Member.Id)
            @($patches | ForEach-Object { ($_.Body | ConvertFrom-Json).status }) | Should -Be @('accepted', 'accepted')
            @($patches | ForEach-Object { $_.Path -replace '^.*/', '' }) | Should -Be @($script:World.Requests.Payload.id)
            @($script:World.Requests.Payload.status) | Should -Be @('accepted', 'accepted')
            @($script:World.Requests.Payload.policySnapshot.policyId) | Should -Be @('tpl-b0', 'tpl-b1')
            @($script:Master.NewRelationships | ForEach-Object { $_.Item.status }) | Should -Be @('active', 'active')
        }

        It 'works in the order create, list, accept, verify, in the right tenant and with a single sign-in of the Member' {
            Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option | Out-Null

            $create = @(Find-WorldEvent -World $script:World -Like 'POST Master /directory/tenantGovernance/governanceRequests')
            $list = @(Find-WorldEvent -World $script:World -Like 'GET Member /directory/tenantGovernance/governanceRequests')
            $accept = @(Find-WorldEvent -World $script:World -Like 'PATCH Member /directory/tenantGovernance/governanceRequests/*')
            $verify = @(Find-WorldEvent -World $script:World -Like 'GET Master /directory/tenantGovernance/governanceRelationships')
            $masterRead = @(Find-WorldEvent -World $script:World -Like 'GET Master /directory/tenantGovernance/governanceRequests')

            $create.Count | Should -Be 2
            $accept.Count | Should -Be 2
            $masterRead.Count | Should -Be 1
            $masterRead[0] | Should -BeLessThan $create[0]
            $create[1] | Should -BeLessThan $list[0]
            $list[$list.Count - 1] | Should -BeLessThan $accept[0]
            $accept[1] | Should -BeLessThan $verify[$verify.Count - 1]
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -in @('POST', 'PATCH') -and $_.Path -like '*/governanceRequests*' -and $_.Kind -ne $(if ($_.Method -eq 'POST') { 'Master' } else { 'Member' }) }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -notin @($script:MasterId, $script:Member.Id) }).Count | Should -Be 0
            $script:World.Connects | Should -Be @($script:MasterId, $script:Member.Id)
        }

        It 'prints the snapshot of every request with the template name, the roles and the applications' {
            Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option | Out-Null

            $lines = @($script:Logged | ForEach-Object { $_.Message })
            @($lines | Where-Object { $_ -like "Snapshot des Requests req-* für member1.example.com: Template 'Bnk-Tier0-01' (Version 3), Rollenzuweisungen: 2, Anwendungen: 1." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -like "Snapshot des Requests req-* für member1.example.com: Template 'Bnk-Tier1-01' (Version 5), Rollenzuweisungen: 1, Anwendungen: 0." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -like '  Rollenzuweisung: Gruppe *: Rolle 1' }).Count | Should -Be 2
            @($lines | Where-Object { $_ -like '  Rollenzuweisung: Gruppe *: Rolle 2' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -like '  Anwendung: App 1 (*)' }).Count | Should -Be 1
        }

        It 'leaves a Member alone whose relationships are all current and writes nothing' {
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 3 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b1' -Version 5 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Mode | Should -Be 'reconciliation'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 2, 0, 0, 0)
            (Get-WriteCalls).Count | Should -Be 0
            $script:World.Sleeps.Count | Should -Be 0
        }

        It 'renews a Stale relationship with a new request and counts it as Renewed once it is active with the new version' {
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 2 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b1' -Version 5 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(0, 1, 1, 0, 0, 0)
            $posts = Get-Posts
            $posts.Count | Should -Be 1
            ($posts[0].Body | ConvertFrom-Json).'tenantGovernancePolicyTemplate@odata.bind' | Should -BeLike '*/tpl-b0'
            (Get-Patches).Count | Should -Be 1
            @($script:Master.NewRelationships | ForEach-Object { $_.Item.policySnapshot.version }) | Should -Be @(3)
        }

        It 'logs a renewed relationship as "aktiv (Version v)" without the word Stale and a new one as before, with Missing' {
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 2 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            Get-Counts -Result $results[0] | Should -Be @(1, 1, 0, 0, 0, 0)
            $lines = @($script:Logged | ForEach-Object { $_.Message })
            @($lines | Where-Object { $_ -eq "member1.example.com: Beziehung zum Template 'Bnk-Tier0-01' ist aktiv (Version 3)." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq "member1.example.com: Beziehung zum Template 'Bnk-Tier1-01' ist aktiv (Version 5, Missing)." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -like "*Beziehung zum Template 'Bnk-Tier0-01' ist aktiv*Stale*" }).Count | Should -Be 0
        }

        It 'prints the step banners of a Member in order and the per template counters, and gives every template line the indent of the template level' {
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 2 | Out-Null
            Mock Write-Log {
                $script:Logged.Add([pscustomobject]@{
                        Level   = if ($Level) { $Level } else { 'INFO' }
                        Message = $Message
                        Counter = $Counter
                        Indent  = $Indent
                    })
            }

            Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option | Out-Null

            $banners = @($script:Logged | Where-Object { $_.Message -match '^(===|---) ' } | ForEach-Object { $_.Message })
            $banners | Should -Be @(
                "=== VORBEREITUNG ===", "=== PHASE 1 $($script:ConsoleDot) MASTER ===", "=== PHASE 2 $($script:ConsoleDot) TEMPLATES ===",
                "=== MEMBER 1 von 1 $($script:ConsoleDot) member1.example.com (reconciliation) ===",
                '--- ABGLEICH ---', '--- REQUESTS ---', '--- ANNAHME ---', '--- PRÜFUNG ---', '=== ZUSAMMENFASSUNG ==='
            )
            @($script:Logged | Where-Object { $_.Message -like 'member1.example.com: Lege den Request*' } | ForEach-Object { $_.Counter }) | Should -Be @('Template 1 von 2', 'Template 2 von 2')
            @($script:Logged | Where-Object { $_.Message -like '*Beziehung zum Template * ist aktiv*' } | ForEach-Object { $_.Counter }) | Should -Be @('Template 1 von 2', 'Template 2 von 2')
            @($script:Logged | Where-Object { $_.Message -like 'member1.example.com: Lege den Request*' -or $_.Message -like '*angelegt (API*' -or $_.Message -like '*angenommen.' } | ForEach-Object { $_.Indent } | Select-Object -Unique) | Should -Be @(2)
        }

        It 'compares the versions as numbers when it decides what is Stale' {
            $script:Master.PolicyTemplates.Clear()
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '10' -Roles 1))
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier1-01' -Id 'tpl-b1' -Version '2' -Roles 1))
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 9 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b1' -Version 10 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            Get-Counts -Result $results[0] | Should -Be @(0, 2, 0, 0, 0, 0)
        }

        It 'creates no second request for a pending template and accepts the existing request in option 1' {
            $pending = Add-TestRequest -World $script:World -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 3

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
            $results[0].Message | Should -BeLike 'Phase 2 abgeschlossen: Created 2, *'
            $posts = Get-Posts
            $posts.Count | Should -Be 1
            ($posts[0].Body | ConvertFrom-Json).'tenantGovernancePolicyTemplate@odata.bind' | Should -BeLike '*/tpl-b1'
            $patches = Get-Patches
            $patches.Count | Should -Be 2
            @($patches | Where-Object { $_.Path -like "*$($pending.id)" }).Count | Should -Be 1
            $pending.status | Should -Be 'accepted'
        }

        It 'does not take an expired request for a pending one' {
            Add-TestRequest -World $script:World -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 3 -ExpiresInDays -1 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
        }

        It 'reports Orphan and Empty as warnings, says nothing about OtherGroup and default, and terminates nothing that is not eligible (createdType other than approvedByAdmin)' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0))
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 3 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b2' -Version 1 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'deleted-template' -Version 1 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-a0' -Version 2 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'default' -Version 1 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 2, 0, 1, 1)
            $warnings = Get-Warnings
            $warnings.Count | Should -Be 2
            @($warnings | Where-Object { $_.Message -like "member1.example.com: Verwaiste Beziehung * (Orphan): Zu ihrer Template-ID 'deleted-template' gibt es im Master kein Template. Sie wird nicht beendet." }).Count | Should -Be 1
            @($warnings | Where-Object { $_.Message -like "member1.example.com: Leere Beziehung * (Empty): Das Template 'Bnk-Tier2-01' hat weder Rollenzuweisungen noch Anwendungen. Sie wird nicht beendet. Sie wird nicht erneuert." }).Count | Should -Be 1
            @($warnings | Where-Object { $_.Message -like "member1.example.com: Leere Beziehung * (Empty): Das Template 'Bnk-Tier2-01' hat weder Rollenzuweisungen noch Anwendungen.*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "*gehört zum Template 'tpl-a0'*(OtherGroup)*" -and $_.Level -eq 'INFO' }).Count | Should -Be 1
            (Get-WriteCalls).Count | Should -Be 0
            @($script:Master.Relationships | Where-Object { $_.status -ne 'active' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.Url -match '(?i)terminat' -or $_.Body -match '(?i)terminat' }).Count | Should -Be 0
        }

        It 'ignores a relationship on the default template: no Orphan, no warning, and the templates are still Missing' {
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'default' -Version 1 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Mode | Should -Be 'reconciliation'
            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
            (Get-Warnings).Count | Should -Be 0
        }

        It 'does not ask for a request for an empty template without a relationship' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0))

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
            $posts = Get-Posts
            $posts.Count | Should -Be 2
            @($posts | Where-Object { $_.Body -like '*tpl-b2*' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like "*Template 'Bnk-Tier2-01' hat weder Rollenzuweisungen noch Anwendungen und keine Beziehung; es wird kein Request angelegt." }).Count | Should -Be 1
        }

        It 'requests only the templates of the group of the Member' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member3.example.com' -Id (New-TestMemberId 3) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member3.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(1, 0, 0, 0, 0, 0)
            $posts = Get-Posts
            $posts.Count | Should -Be 1
            ($posts[0].Body | ConvertFrom-Json).'tenantGovernancePolicyTemplate@odata.bind' | Should -BeLike '*/tpl-a0'
        }

        It 'falls back to beta for every request when v1.0 fails, logs the fallback and reaches Ready' {
            $script:Master.RequestsRejectV1 = $true

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
            $posts = Get-Posts
            $posts.Api | Should -Be @('v1.0', 'beta', 'v1.0', 'beta')
            $betaBodies = @($posts | Where-Object { $_.Api -eq 'beta' } | ForEach-Object { $_.Body | ConvertFrom-Json })
            $betaBodies[0].'governancePolicyTemplate@odata.bind' | Should -Be 'https://graph.microsoft.com/beta/directory/tenantGovernance/governancePolicyTemplates/tpl-b0'
            $betaBodies[1].'governancePolicyTemplate@odata.bind' | Should -Be 'https://graph.microsoft.com/beta/directory/tenantGovernance/governancePolicyTemplates/tpl-b1'
            @($posts | Where-Object { $_.Api -eq 'beta' } | ForEach-Object { $_.Url }) | Should -Be @(
                'https://graph.microsoft.com/beta/directory/tenantGovernance/governanceRequests'
                'https://graph.microsoft.com/beta/directory/tenantGovernance/governanceRequests'
            )
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*mit v1.0 fehlgeschlagen*Rückfall auf beta*' }).Count | Should -Be 2
            $script:World.Requests.Count | Should -Be 2
            (Get-Patches).Count | Should -Be 2
        }

        It 'treats the refusal because of an active relationship as Current, not as an error, and accepts nothing' {
            $script:Master.RefuseWhenRelationshipExists = $true
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b0' -Version 2 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'tpl-b1' -Version 5 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 2, 0, 0, 0)
            (Get-Posts).Count | Should -Be 1
            (Get-Patches).Count | Should -Be 0
            $script:World.Requests.Count | Should -Be 0
            $warnings = Get-Warnings
            @($warnings | Where-Object { $_.Message -like "*'Bnk-Tier0-01' ist veraltet*lehnt den Request ab*" }).Count | Should -Be 1
        }

        It 'fails the Member when a request is refused although no active relationship exists' {
            Add-TestFailure -Tenant $script:Master -Pattern 'governanceRequests' -Method POST -Status 409 -Message 'A request for this template already exists.'

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeLike "*'Bnk-Tier0-01' wurde abgelehnt*aber es besteht keine aktive Beziehung*Die übrigen 1 Template(s) wurden nicht bearbeitet.*"
            (Get-Posts).Count | Should -Be 1
            (Get-Patches).Count | Should -Be 0
        }

        It 'leaves declined requests pending without treating the valid state as a failure' {
            Mock Approve-GovernanceRequest { 'Declined' }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Pending'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 0, 2, 0, 0)
            $results[0].Message | Should -BeLike 'Phase 2 abgeschlossen; 2 Governance Request(s) bleiben gültig und offen zur Annahme*'
            (Get-Posts).Count | Should -Be 2
            (Get-Patches).Count | Should -Be 0
            @($script:World.Requests.Payload.status) | Should -Be @('pending', 'pending')
            $script:Master.NewRelationships.Count | Should -Be 0
        }

        It 'fails the Member and names the timeout when the relationship does not become active, after the backoff 2, 4, 8, 16, 30' {
            $script:Master.RelationshipPropagationReads = 100000
            $option = $script:Option + @{ TimeoutMinutes = 1 }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $option

            $results[0].Status | Should -Be 'Failed'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 0, 0, 0, 0)
            $results[0].Message | Should -BeLike "*Die Beziehung zum Template 'Bnk-Tier0-01' ist nach 60 Sekunden nicht aktiv mit der Version 3 sichtbar (Propagation-Timeout); der Request wurde angenommen.*"
            (Get-Patches).Count | Should -Be 2
            $script:World.Sleeps | Should -Be @(2, 4, 8, 16, 30)
        }

        It 'waits with the backoff 2, 4 until the Member sees the new requests and then goes on' {
            $script:Member.RequestVisibilityReads = 2

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $script:World.Sleeps | Should -Be @(2, 4)
        }

        It 'waits with the backoff 2, 4 until the Master shows the new relationships and counts them only then' {
            $script:Master.RelationshipPropagationReads = 2

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-Counts -Result $results[0] | Should -Be @(2, 0, 0, 0, 0, 0)
            $script:World.Sleeps | Should -Be @(2, 4)
        }

        It 'sends nothing under -WhatIf and prints every request it would send, for a Member with a relationship on default' {
            Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId 'default' -Version 1 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly -Option $script:Option

            $results[0].Status | Should -Be 'Planned'
            $results[0].Message | Should -BeLike 'WhatIf (Phase 2): 2 Request(s) würden angelegt und angenommen; es wurde nichts gesendet (Created 0, *'
            (Get-WriteCalls).Count | Should -Be 0
            $script:World.Requests.Count | Should -Be 0
            $lines = @($script:Logged | ForEach-Object { $_.Message })
            @($lines | Where-Object { $_ -eq "WhatIf:   POST $($script:RequestsEndpoint) mit governedTenantId $($script:Member.Id) und tenantGovernancePolicyTemplate@odata.bind $($script:PolicyTemplatesEndpoint)/tpl-b0 (Template 'Bnk-Tier0-01', Version 3, Missing)." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq "WhatIf:   POST $($script:RequestsEndpoint) mit governedTenantId $($script:Member.Id) und tenantGovernancePolicyTemplate@odata.bind $($script:PolicyTemplatesEndpoint)/tpl-b1 (Template 'Bnk-Tier1-01', Version 5, Missing)." }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq 'WhatIf: Es wurden nur Anmeldungen und lesende Aufrufe ausgeführt; keine Rolle aktiviert, keine Einladung gesendet, keine Requests angelegt oder angenommen.' }).Count | Should -Be 1
        }

        It 'sends nothing under -WhatIf for a Member in the mode onboarding with a valid invitation either' {
            Add-TestInvitation -Master $script:Master -Member $script:Member | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly -Option $script:Option

            $results[0].Mode | Should -Be 'onboarding'
            $results[0].Status | Should -Be 'Planned'
            (Get-WriteCalls).Count | Should -Be 0
        }

        It 'stops at the first request that cannot be created, names the template it did not process and accepts nothing' {
            Add-TestFailure -Tenant $script:Master -Pattern 'governanceRequests' -Method POST -Status 500 -Message 'Serverfehler'

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 0, 0, 0, 0)
            $results[0].Message | Should -BeLike "*'Bnk-Tier0-01' konnte nicht angelegt werden*weder mit v1.0 noch mit beta*Die übrigen 1 Template(s) wurden nicht bearbeitet.*"
            (Get-Posts).Api | Should -Be @('v1.0', 'beta')
            (Get-Patches).Count | Should -Be 0
        }

        It 'still accepts and verifies the requests that were created before a later one failed' {
            Add-TestFailure -Tenant $script:Master -Pattern 'governanceRequests' -Method POST -Status 500 -Message 'Serverfehler' -Skip 1

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            Get-Counts -Result $results[0] | Should -Be @(1, 0, 0, 0, 0, 0)
            $results[0].Message | Should -BeLike "*'Bnk-Tier1-01' konnte nicht angelegt werden*"
            (Get-Patches).Count | Should -Be 1
            @($script:Master.NewRelationships | ForEach-Object { $_.Item.policySnapshot.policyId }) | Should -Be @('tpl-b0')
        }

        It 'goes on with the next Member when a Member fails in Phase 2' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null
            Add-TestFailure -Tenant $script:Member -Pattern 'governanceRequests/' -Method PATCH -Status 403 -Message 'Forbidden'

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com') -Option $script:Option

            $results.Status | Should -Be @('Failed', 'Ready')
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 0, 2, 0, 0)
            $results[0].Message | Should -BeLike "*'Bnk-Tier0-01' konnte nicht angenommen werden*2 Request(s) bleiben offen*"
            Get-Counts -Result $results[1] | Should -Be @(2, 0, 0, 0, 0, 0)
        }

        It 'keeps a token that Graph echoes in an error out of the message, the log and the result' {
            $token = New-SignInToken
            Add-TestFailure -Tenant $script:Member -Pattern 'governanceRequests/' -Method PATCH -Status 500 -Message "Serverfehler mit Bearer $token"

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            $everything = ($results | ConvertTo-Json -Depth 10) + ($script:Logged | ConvertTo-Json -Depth 10)
            $everything | Should -Match 'Bearer <redacted>'
            $everything | Should -Not -Match 'eyJ'
            $everything.Contains($token) | Should -BeFalse
        }

        It 'sends no write call without -ConfigurationPath, so that Phase 1 behaves as before' {
            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            Get-Counts -Result $results[0] | Should -Be @(0, 0, 0, 0, 0, 0)
            (Get-Posts).Count | Should -Be 0
            (Get-Patches).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Path '*/governanceRequests').Count | Should -Be 0
        }
    }

    Context 'role renewal (only with -RenewExpiringRole) and the activation duration (none of its own unless the operator gave one)' {
        BeforeEach {
            $script:BatchAutoRenew = $true
            Mock Write-Log $script:LogMock
        }

        It 'renews the role of a Member that ends in 4 minutes before its first governance call, signs in again and goes on with the next Member' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $first -EndMinutes 4
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Invited', 'Invited')
            $results[0].RoleActivated | Should -BeTrue
            $results[1].RoleActivated | Should -BeFalse
            $posts = @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests')
            $posts.TenantId | Should -Be @($first.Id, $first.Id)
            @($posts.Body | ConvertFrom-Json).action | Should -Be @('selfDeactivate', 'selfActivate')
            @((@($posts.Body | ConvertFrom-Json))[1].PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'

            # Vor der Erneuerung kein Governance-Aufruf im Member, danach die zweite Anmeldung und der Lesezugriff.
            $memberPosts = @(Find-WorldEvent -World $script:World -Like 'POST Member */roleAssignmentScheduleRequests')
            $memberReads = @(Find-WorldEvent -World $script:World -Like 'GET Member */tenantGovernance/*')
            $secondSignIn = @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member')
            @($memberReads | Where-Object { $_ -lt $memberPosts[1] }).Count | Should -Be 0
            $secondSignIn.Count | Should -Be 1
            $secondSignIn[0] | Should -BeGreaterThan $memberPosts[1]
            $memberReads[0] | Should -BeGreaterThan $secondSignIn[0]
            $script:World.Engine.Stored.TenantId | Should -Be @($first.Id)
            @($first.Active | Where-Object { $_.roleDefinitionId -eq $script:TgaId }).Count | Should -Be 1

            @($script:Logged | Where-Object { $_.Message -match '^Rolle erneuert: Restlaufzeit vorher [34] Minuten, aktiviert für 480 Minuten$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -in @('WARN', 'ERROR') }).Count | Should -Be 0
        }

        It 'renews the Master role before the first Member signs in' {
            Set-ExpiringRole -Tenant $script:Master -EndMinutes 4
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $masterPosts = @(Find-WorldEvent -World $script:World -Like 'POST Master */roleAssignmentScheduleRequests')
            $masterPosts.Count | Should -Be 2
            $memberConnect = @(Find-WorldEvent -World $script:World -Like 'CONNECT Member')
            $masterPosts[1] | Should -BeLessThan $memberConnect[0]
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Master').Count | Should -Be 1
            @(Get-WorldCall -World $script:World -Kind Master -Method POST -Path '*/roleAssignmentScheduleRequests' | ForEach-Object { ($_.Body | ConvertFrom-Json).action }) |
                Should -Be @('selfDeactivate', 'selfActivate')
            ([datetime] $script:Master.Active[0].endDateTime).ToUniversalTime() | Should -BeGreaterThan ([datetime]::UtcNow.AddMinutes(470))
        }

        It 'renews the Global Administrator fallback role of a Member and warns once' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $member -Role GA -EndMinutes 4

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleUsed | Should -Be $script:GaName
            $results[0].RoleActivated | Should -BeTrue
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests' | ForEach-Object { ($_.Body | ConvertFrom-Json).roleDefinitionId }) |
                Should -Be @($script:GaId, $script:GaId)
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Rückfall auf 'Global Administrator'*ist bereits aktiv, Restlaufzeit * Minuten, und wird erneuert*" }).Count | Should -Be 1
        }

        It 'fails a Member without -RenewExpiringRole, deactivates nothing, says to deactivate the role in the portal and goes on with the next Member' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $first -EndMinutes 4
            $second = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com') -NoRenew

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "^Die Rolle 'Tenant Governance Administrator' in 'member1\.example\.com' ist aktiv und endet in [34] Minuten \(erforderlich sind mindestens 15\)\. Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole\."
            $results[0].Message | Should -Match 'im Entra Admin Center.*deaktivieren und das Skript erneut starten'
            $results[0].RoleActivated | Should -BeFalse
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 0
            @($first.Active | Where-Object { $_.roleDefinitionId -eq $script:TgaId }).Count | Should -Be 1
            $script:World.Connects | Should -Be @($script:MasterId, $first.Id, $second.Id)
        }

        It 'aborts the run before the first Member without -RenewExpiringRole when the Master role ends soon, and deactivates nothing' {
            Set-ExpiringRole -Tenant $script:Master -EndMinutes 4
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            { Invoke-TestBatch -Member @('member1.example.com') -NoRenew } |
                Should -Throw -ExpectedMessage "*vor dem ersten Member abgebrochen*Master 'master.example.com'*nur mit -RenewExpiringRole*"

            @(Get-WorldCall -World $script:World -Method POST -Kind Master -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 0
            @($script:Master.Active).Count | Should -Be 1
            $script:World.Connects | Should -Be @($script:MasterId)
        }

        It 'fails a Member whose re-activation is refused for lack of a duration after the deactivation, says so, and goes on with the next Member' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ DurationRefusal = 'The following policy rules failed: ["ExpirationRule"]' }
            Set-ExpiringRole -Tenant $first -EndMinutes 4
            $second = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "^Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle 'Tenant Governance Administrator' in 'member1\.example\.com' wurde deaktiviert, die erneute Aktivierung scheiterte aber: Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben\."
            $results[0].RoleActivated | Should -BeFalse
            @($first.Active | Where-Object { $_.roleDefinitionId -eq $script:TgaId }).Count | Should -Be 0
            $script:World.Connects | Should -Be @($script:MasterId, $first.Id, $second.Id)
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'fails a Member whose re-activation is refused by the ExpirationRule for the duration the operator gave, reports the tenant message, and goes on' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ MaximumActivationMinutes = 120 }
            Set-ExpiringRole -Tenant $first -EndMinutes 4
            $second = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com') -Option @{ RoleActivationDurationMinutes = 600 }

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "^Rolle deaktiviert, Neuaktivierung fehlgeschlagen: Die Rolle 'Tenant Governance Administrator' in 'member1\.example\.com' wurde deaktiviert"
            $results[0].Message | Should -Match 'ExpirationRule\): Die angeforderte Dauer von 600 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig'
            $results[0].Message | Should -Match 'Meldung des Tenants: error\.code=''RoleAssignmentRequestPolicyValidationFailed'', error\.message=''The following policy rules failed: \["ExpirationRule"\]'''
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 2
            $script:World.Connects | Should -Be @($script:MasterId, $first.Id, $second.Id)
        }

        It 'fails a Member whose selfDeactivate fails, leaves the role active and goes on with the next Member' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $first -EndMinutes 4
            Add-TestFailure -Tenant $first -Pattern 'roleAssignmentScheduleRequests' -Method POST -Status 400 -Times 1 -Message 'Die Deaktivierung wurde abgelehnt.'
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "PIM-Deaktivierung der Rolle 'Tenant Governance Administrator' ist fehlgeschlagen.*Die Deaktivierung wurde abgelehnt"
            $results[0].Message | Should -Not -Match 'Rolle deaktiviert, Neuaktivierung fehlgeschlagen'
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 1
            @($first.Active | Where-Object { $_.roleDefinitionId -eq $script:TgaId }).Count | Should -Be 1
        }

        It 'aborts the run before the first Member when the Master re-activation fails after the deactivation' {
            Set-ExpiringRole -Tenant $script:Master -EndMinutes 4
            $script:Master.DurationRefusal = 'ExpirationRule'
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            { Invoke-TestBatch -Member @('member1.example.com') } |
                Should -Throw -ExpectedMessage "*vor dem ersten Member abgebrochen*Master 'master.example.com'*Rolle deaktiviert, Neuaktivierung fehlgeschlagen*Das Tenant verlangt eine Aktivierungsdauer*"

            $script:World.Connects | Should -Be @($script:MasterId)
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'fails a Member whose active role was assigned directly and ends soon, without touching it, and goes on' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $first -EndMinutes 4 -AssignmentType 'Assigned'
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match "direkt als aktiv zugewiesen \(assignmentType 'Assigned'\).*erneuert nur PIM-Aktivierungen"
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 0
            @($first.Active).Count | Should -Be 1
        }

        It 'fails a Member whose role was activated less than 5 minutes ago and says how long to wait' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $first -EndMinutes 4 -StartedMinutes 2

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match "wurde erst vor 2 Minuten aktiviert.*Bitte noch 3 Minuten warten.*Es wurde nichts deaktiviert"
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 0
        }

        It 'plans a Member whose role has to be renewed under -WhatIf and writes nothing' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $member -EndMinutes 4

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Planned'
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].RoleActivated | Should -BeFalse
            $results[0].Message | Should -Match "^WhatIf \(Modus onboarding\): Die Rolle 'Tenant Governance Administrator' ist aktiv, hat aber nur noch [34] Minuten Restlaufzeit, und würde deaktiviert und ohne eigene Dauer \(der Tenant legt sie fest\) neu aktiviert\. Danach würde die Einladung geprüft"
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'GET Member */tenantGovernance/*').Count | Should -Be 0
            @($member.Active).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -match "^WhatIf: Die Rolle 'Tenant Governance Administrator' in member1\.example\.com ist aktiv, hat aber nur noch [34] Minuten Restlaufzeit, und würde deaktiviert und ohne eigene Dauer \(der Tenant legt sie fest\) neu aktiviert\.$" }).Count | Should -Be 1
        }

        It 'plans a renewal with the duration the operator gave under -WhatIf' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $member -EndMinutes 4

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly -Option @{ RoleActivationDurationMinutes = 90 }

            $results[0].Status | Should -Be 'Planned'
            $results[0].Message | Should -Match 'und würde deaktiviert und für 90 Minuten neu aktiviert\.'
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'stops under -WhatIf as well without -RenewExpiringRole: the Member is Failed with the hint, because the real run would stop' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $member -EndMinutes 4

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly -NoRenew

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match 'nur mit -RenewExpiringRole'
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'plans every Member and signs in to none when the Master role has to be renewed under -WhatIf' {
            Set-ExpiringRole -Tenant $script:Master -EndMinutes 4
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -PlanOnly

            $results[0].Status | Should -Be 'Planned'
            $results[0].Message | Should -Match "^WhatIf: Die Rolle 'Tenant Governance Administrator' im Master ist aktiv, hat aber nur noch [34] Minuten Restlaufzeit, und würde deaktiviert und ohne eigene Dauer \(der Tenant legt sie fest\) neu aktiviert\. Erst danach .*nicht angemeldet"
            $script:World.Connects | Should -Be @($script:MasterId)
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'activates every tenant role without a duration of its own when the operator gave none: each tenant decides' {
            $script:Master.ActivationDefaultMinutes = 1440
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')
            $member.ActivationDefaultMinutes = 30

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $posts = @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests')
            $posts.Kind | Should -Be @('Master', 'Member')

            foreach ($post in $posts) {
                @(($post.Body | ConvertFrom-Json).PSObject.Properties.Name) | Should -Not -Contain 'scheduleInfo'
            }

            @($script:Logged | Where-Object { $_.Message -like 'Aktivierungsdauer:*' }).Message |
                Should -Be @(
                    'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)'
                    'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest (die aktive Zuweisung nennt das Ende)'
                )
            @($script:Logged | Where-Object { $_.Message -like '*vom Tenant festgelegte Dauer: 1440 Minuten)*' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like '*vom Tenant festgelegte Dauer: 30 Minuten)*' }).Count | Should -Be 1
            @($script:Master.Active | Where-Object { $_.roleDefinitionId -eq $script:TgaId }).Count | Should -Be 1
        }

        It 'sends an operator value to every tenant as it is: a tenant that refuses it fails alone, nothing is capped or retried' {
            $script:Master.MaximumActivationMinutes = 480
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ MaximumActivationMinutes = 120 }
            $second = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Eligible @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com') -Option @{ RoleActivationDurationMinutes = 300 }

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match 'ExpirationRule\): Die angeforderte Dauer von 300 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig'
            $results[0].Message | Should -Match 'Meldung des Tenants: error\.code='
            $results[0].RoleActivated | Should -BeFalse
            $results[1].RoleActivated | Should -BeTrue
            $posts = @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests')
            $posts.Kind | Should -Be @('Master', 'Member', 'Member')
            @($posts.Body | ConvertFrom-Json).scheduleInfo.expiration.duration | Should -Be @('PT5H', 'PT5H', 'PT5H')
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Maximum*' }).Count | Should -Be 0
            $script:World.Connects | Should -Be @($script:MasterId, $first.Id, $second.Id)
        }

        It 'fails a Member whose tenant requires a duration when the operator gave none, activates nothing and goes on' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ DurationRefusal = 'The following policy rules failed: ["ExpirationRule"]' }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match '^Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben\. Die PIM-Aktivierung der Rolle ''Tenant Governance Administrator'' wurde ohne eigene Dauer angefordert'
            $results[0].RoleActivated | Should -BeFalse
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 1
            @($first.Active).Count | Should -Be 0
        }

        It 'activates a tenant that requires a duration when the operator gave one' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ DurationRefusal = 'ExpirationRule' } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option @{ RoleActivationDurationMinutes = 90 }

            $results[0].Status | Should -Be 'Invited'
            @((Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests')[0].Body | ConvertFrom-Json).scheduleInfo.expiration.duration |
                Should -Be 'PT1H30M'
        }

        It 'aborts the run before the first Member when the Master requires a duration and the operator gave none' {
            $script:Master.DurationRefusal = 'ExpirationRule'
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            { Invoke-TestBatch -Member @('member1.example.com') } |
                Should -Throw -ExpectedMessage "*vor dem ersten Member abgebrochen*Master 'master.example.com'*Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben.*"

            $script:World.Connects | Should -Be @($script:MasterId)
            @(Get-WorldCall -World $script:World -Method POST -Kind Master -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 1
        }

        It 'keeps the 15-minute rule for what the tenant grants: a Member with a 10-minute activation is Failed and the next Member goes on' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')
            $first.ActivationDefaultMinutes = 10
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -Match 'Restlaufzeit.*mindestens 15.*durch: Rolle'
            $results[0].RoleActivated | Should -BeTrue
        }

        It 'never reads the PIM policy in any tenant' {
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            @(Get-WorldCall -World $script:World -Path '*policies*').Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like '*policies*').Count | Should -Be 0
        }
    }

    Context 'a Master account in a Member (delegation, GDAP)' {
        BeforeEach {
            Mock Write-Log $script:LogMock
            # Der Master hält beide Rollen nur berechtigt: Er aktiviert Tenant Governance Administrator, und seine PIM-Abfragen
            # zeigen beide Rollen mit Anzeigename und ID (die Master-Sitzung merkt sich die IDs).
            Set-TestRoles -Tenant $script:Master -Eligible @('TGA', 'GA')
            $script:StopMessage = 'Das Konto ist ein delegierter Administrator ohne Benutzerobjekt und hat die Rolle nicht im Token. Gruppenmitgliedschaft im Master und die Rolle im Template prüfen.'
        }

        It 'takes the role of the Member account from the token: no /me, no PIM call, no activation, no second sign-in' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('TGA') }

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results.Count | Should -Be 1
            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleUsed | Should -Be 'Tenant Governance Administrator (Delegation)'
            $results[0].RoleActivated | Should -BeFalse
            $results[0].InvitationId | Should -Match '^inv-'

            @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -eq $member.Id -and ($_.Path -like '/me' -or $_.Path -like '*roleManagement*' -or $_.Method -notin @('GET', 'POST')) }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Kind Member -Path '*roleManagement*').Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Kind Member -Path '/me').Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'CONNECT Member').Count | Should -Be 1
            @($script:World.Engine.Msal.Calls | Where-Object { $_.TenantId -eq $member.Id -and -not $_.Cached }).Count | Should -Be 0
            $script:World.Engine.Stored.TenantId | Should -Be @($script:MasterId)

            # Im Member bleibt der fachliche Einladungs-Lesezugriff; eine zweite generische Rollen-Leseprobe entfällt.
            @(Get-WorldCall -World $script:World -Kind Member | ForEach-Object { '{0} {1}' -f $_.Method, $_.Path }) |
                Should -Be @('GET /directory/tenantGovernance/governanceInvitations', 'POST /directory/tenantGovernance/governanceInvitations')

            @($script:Logged | Where-Object { $_.Message -match '^Rolle über Delegation im Token, Restlaufzeit (59|60) Minuten \(begrenzt durch: Token\)$' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -in @('WARN', 'ERROR') }).Count | Should -Be 0
        }

        It 'shows the role with (Delegation) and RoleActivated false in the result, also for a Member that is ready without a configuration' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('TGA') }
            Add-TestRelationship -Master $script:Master -Member $member | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Ready'
            $results[0].Mode | Should -Be 'reconciliation'
            $results[0].RoleUsed | Should -Be 'Tenant Governance Administrator (Delegation)'
            $results[0].RoleActivated | Should -BeFalse
            @(Get-WorldCall -World $script:World -Kind Member -Method POST).Count | Should -Be 0
        }

        It 'uses Global Administrator when that is the only role in the token, with one WARNING' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA') } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleUsed | Should -Be 'Global Administrator (Delegation)'
            $results[0].RoleActivated | Should -BeFalse
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "Rückfall auf 'Global Administrator' in 'member1.example.com'*Delegation*" }).Count | Should -Be 1
            @(Get-WorldCall -World $script:World -Kind Member -Path '*roleManagement*').Count | Should -Be 0
        }

        It 'prefers Tenant Governance Administrator when the token holds both roles' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA', 'TGA') } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].RoleUsed | Should -Be 'Tenant Governance Administrator (Delegation)'
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' }).Count | Should -Be 0
        }

        It 'fails only that Member with the agreed message when neither role is in the token, and goes on with the next Member' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @() }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Failed', 'Invited')
            $results[0].Message | Should -BeExactly $script:StopMessage
            $results[0].RoleActivated | Should -BeFalse
            $results[1].RoleUsed | Should -Be 'Tenant Governance Administrator'

            $calls = @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -eq $first.Id })
            $calls.Count | Should -Be 1
            $calls[0].Path | Should -Be '/me'
            @($script:Logged | Where-Object { $_.Message -like "Rollen-IDs im Token (Claim wids) von 'admin@member1.example.com' in 'member1.example.com': keine. Gesuchte Rollen laut Master-Sitzung: Tenant Governance Administrator = $script:TgaId; Global Administrator = $script:GaId." }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "member1.example.com: $($script:StopMessage)" }).Count | Should -Be 1
        }

        It 'uses the role in the token after the HTTP 400 when the token carries no idp' {
            $first = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('TGA'); OmitIdp = $true }

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleUsed | Should -Be 'Tenant Governance Administrator (Delegation)'
            $calls = @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -eq $first.Id -and $_.Path -notlike '*tenantGovernance*' })
            $calls.Count | Should -Be 1
            $calls[0].Path | Should -Be '/me'
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
        }

        It 'handles a delegated Member and a Member with its own role in one run, each on its own path' {
            $delegated = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('TGA') }
            $own = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Eligible @('TGA')

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $results.Status | Should -Be @('Invited', 'Invited')
            $results.RoleUsed | Should -Be @('Tenant Governance Administrator (Delegation)', 'Tenant Governance Administrator')
            $results.RoleActivated | Should -Be @($false, $true)
            @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -eq $delegated.Id -and $_.Path -like '*roleManagement*' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -eq $own.Id -and $_.Path -like '*roleManagement*' }).Count | Should -BeGreaterThan 0
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 1
        }

        It 'keeps (Delegation) in the result of a Member that fails after its role was taken from the token' {
            Mock Confirm-GovernanceInvitation { $null }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('TGA') } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option @{ TimeoutMinutes = 1 }

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -Match 'Propagation-Timeout'
            $results[0].RoleUsed | Should -Be 'Tenant Governance Administrator (Delegation)'
            $results[0].RoleActivated | Should -BeFalse
        }

        It 'runs Phase 2 for the delegated Member with the role from the token: the Member reads and accepts the request' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 1))
            $option = @{ ConfigurationPath = (New-TestConfiguration -Master 'master.example.com' -Group @{ tenantGroupBank = @('member1.example.com') }) }
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('TGA') }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Created | Should -Be 1
            $results[0].RoleUsed | Should -Be 'Tenant Governance Administrator (Delegation)'
            @(Get-WorldCall -World $script:World -Method PATCH -Kind Member -Path '*/governanceRequests/*').Count | Should -Be 1
            @(Get-WorldCall -World $script:World | Where-Object { $_.TenantId -eq $member.Id -and ($_.Path -like '/me' -or $_.Path -like '*roleManagement*') }).Count | Should -Be 0
        }

        It 'learns the ID of a role from the snapshot of the relationship when the Master account does not hold that role' {
            Set-TestRoles -Tenant $script:Master -Active @('TGA')
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA') }
            $roleTemplate = [pscustomobject]@{ id = $script:GaId; name = 'Global Administrator' }
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'tpl-b0' -Version 3 -RoleTemplate @($roleTemplate) | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Ready'
            $results[0].RoleUsed | Should -Be 'Global Administrator (Delegation)'
        }

        It 'learns the ID of a role from the policy templates when the Master account does not hold that role' {
            Set-TestRoles -Tenant $script:Master -Active @('TGA')
            $template = New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 1
            $template.delegatedAdministrationRoleAssignments[0].roleTemplates = @([pscustomobject]@{ id = $script:GaId; name = 'Global Administrator' })
            $script:Master.PolicyTemplates.Add($template)
            $option = @{ ConfigurationPath = (New-TestConfiguration -Master 'master.example.com' -Group @{ tenantGroupBank = @('member1.example.com') }) }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA') } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $option

            $results[0].Status | Should -Be 'Ready'
            $results[0].RoleUsed | Should -Be 'Global Administrator (Delegation)'
        }

        It 'does not recognize that role when no lookup of the Master session shows its ID' {
            Set-TestRoles -Tenant $script:Master -Active @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA') } | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com')

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeExactly $script:StopMessage
            @($script:Logged | Where-Object { $_.Message -like "*Global Administrator = nicht aus der Master-Sitzung ermittelt*" }).Count | Should -Be 1
        }

        It 'starts every run with an empty table of role IDs: an ID learned in an earlier run does not count' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA') } | Out-Null

            $first = Invoke-TestBatch -Member @('member1.example.com')
            $first[0].Status | Should -Be 'Invited'

            Set-TestRoles -Tenant $script:Master -Active @('TGA')
            $second = Invoke-TestBatch -Member @('member1.example.com')

            $second[0].Status | Should -Be 'Failed'
            $second[0].Message | Should -BeExactly $script:StopMessage
        }

        It 'keeps every token out of the log and the results, also from the new log lines and the stop message' {
            $delegated = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option @{ Delegated = $true; DelegatedRoles = @('GA') }
            $refused = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Option @{ Delegated = $true; DelegatedRoles = @() }

            $results = Invoke-TestBatch -Member @('member1.example.com', 'member2.example.com')

            $tokens = @($delegated, $refused, $script:Master | ForEach-Object { $script:World.Engine.Tokens[$_.Id].Token })
            $tokens.Count | Should -Be 3
            $output = (@($script:Logged | ForEach-Object { $_.Message }) + @($results | ConvertTo-Json -Depth 6)) -join [Environment]::NewLine

            foreach ($token in $tokens) {
                $token | Should -Match '^eyJ|^[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.'
                $output | Should -Not -Match ([regex]::Escape($token))
            }

            $results.Status | Should -Be @('Invited', 'Failed')
        }
    }

    Context 'termination of orphaned and empty relationships (the question comes first, the termination comes last)' {
        BeforeAll {
            # Eine aktive Beziehung, deren Snapshot die Rollen (Anzeigename und ID) den Master-Gruppen im Member gewährt.
            function Add-GrantingRelationship {
                param(
                    [Parameter(Mandatory)]
                    [string] $PolicyId,

                    [object] $Version = 1,

                    [string[]] $Role = @('TGA', 'RA'),

                    [string] $CreatedType = 'approvedByAdmin',

                    [string] $Status = 'active'
                )

                $roleTemplates = @(
                    foreach ($key in $Role) {
                        $definition = Get-TestRole -Key $key
                        [pscustomobject]@{ id = $definition.Id; name = $definition.Name }
                    }
                )
                $parameters = @{
                    Master       = $script:Master
                    Member       = $script:Member
                    PolicyId     = $PolicyId
                    Version      = $Version
                    CreatedType  = $CreatedType
                    Status       = $Status
                    RoleTemplate = $roleTemplates
                }

                return Add-TestRelationship @parameters
            }

            function Get-TerminationPatch {
                return , @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRelationships/*')
            }

            function Get-Warning {
                # Einzeln in die Pipeline geben: Mit ", @(...)" sähe "Get-Warning | Where-Object" nur ein einziges Objekt,
                # und eine Zählung "genau eine Warnung" prüfte nur "mindestens eine".
                $script:Logged | Where-Object { $_.Level -eq 'WARN' }
            }

            function Get-TerminationCount {
                param([object] $Result)

                return @($Result.Created, $Result.Current, $Result.Orphans, $Result.Empty, $Result.Terminated, $Result.TerminationFailed, $Result.TerminationSkipped)
            }

            # $Count verwaiste Beziehungen (policyId deleted-1 bis deleted-N) ohne Rollen im Snapshot; der Schutz vor der
            # Selbstaussperrung greift für sie nie.
            function Add-OrphanSet {
                param([int] $Count)

                return , @(
                    for ($number = 1; $number -le $Count; $number++) {
                        Add-GrantingRelationship -PolicyId "deleted-$number" -Role @()
                    }
                )
            }

            # Die Liste der Kandidaten, wie die Phase BEENDEN sie in ihren Meldungen ausgibt.
            function Get-CandidateListText {
                param([object[]] $Relationship)

                return (@($Relationship | ForEach-Object { "$($_.id) (Orphan, policyId '$($_.policySnapshot.policyId)', Template (keines))" }) -join '; ')
            }
        }

        BeforeEach {
            Mock Write-Log $script:LogMock
            $script:Bank0 = New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 1
            $script:Bank1 = New-RawTemplate -Name 'Bnk-Tier1-01' -Id 'tpl-b1' -Version '5' -Roles 1

            foreach ($template in @($script:Bank0, $script:Bank1, (New-RawTemplate -Name 'Atr-Tier0-01' -Id 'tpl-a0' -Version '2' -Roles 1), (New-RawTemplate -Name 'default' -Id 'default'))) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $groups = @{ tenantGroupBank = @('member1.example.com', 'member2.example.com') }
            $script:Option = @{ ConfigurationPath = (New-TestConfiguration -Master 'master.example.com' -Group $groups) }
            $script:ScopesWithTermination = [string[]] ($script:MemberRequiredScopes + $script:TerminationScope)

            # Die Rückfrage: je Frage die nächste Antwort aus der Warteschlange (ohne Antwort: Nein). Die Marke QUESTION im
            # Ereignisprotokoll der Welt zeigt, wann gefragt wurde.
            $script:PromptMode = 'Ask'
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Asked = [System.Collections.Generic.List[object]]::new()
            # Ein Haken für Tests: Der Master ändert etwas, kurz nachdem der Operator geantwortet hat.
            $script:AfterAnswer = $null
            Mock Get-TerminationPromptMode { $script:PromptMode }
            Mock Read-TerminationAnswer {
                $script:Asked.Add([pscustomobject]@{ Question = $Prompt; ExpectedInput = $ExpectedInput; Detail = @($Detail) })
                $script:World.Events.Add('QUESTION')

                if ($script:AfterAnswer) {
                    & $script:AfterAnswer
                }

                if ($script:Answers.Count -gt 0) {
                    $answer = $script:Answers.Dequeue()

                    if ($answer -is [bool]) {
                        if ($answer) {
                            return $ExpectedInput
                        }

                        return ''
                    }

                    return $answer
                }

                return ''
            }

            # Hauptweg: ein Master-Konto im Member (Delegation, GDAP); sein Token trägt beide Rollen, weil das Template sie gewährt.
            $memberOption = @{ Delegated = $true; DelegatedRoles = @('TGA', 'RA'); Scopes = $script:ScopesWithTermination }
            $script:Member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option $memberOption
        }

        It 'asks first, then creates, accepts and verifies the requests, and terminates the confirmed orphan last, with the Master account in the Member (delegation)' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 1, 0, 0)
            $results[0].Message | Should -Be 'Phase 2 abgeschlossen: Created 1, Renewed 0, Current 1, Pending 0, Orphans 1, Empty 0, Terminated 1, TerminationFailed 0, TerminationSkipped 0.'
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation); Beenden: $script:RaName (Delegation)"
            $results[0].RoleActivated | Should -BeFalse

            $script:Asked.Count | Should -Be 1
            $script:Asked[0].Question | Should -BeLike "Beenden 1 von 1: Zum Beenden der Beziehung $($orphan.id) die ersten 8 Zeichen der Beziehungs-ID eingeben*"
            $script:Asked[0].Detail | Should -Contain "Beenden 1 von 1: Beziehung (ID: $($orphan.id)) mit dem Tenant member1.example.com (Tenant-ID: $($script:Member.Id)) — Grund: kein zugehöriges Template (fehlende Template-ID: deleted-template)."
            $orphan.status | Should -Be 'terminated'
            @($script:Logged | Where-Object { $_.Message -like "member1.example.com: Beziehung $($orphan.id) (policyId 'deleted-template', Template (keines)): Eingabe*Antwort: Ja, Ergebnis: zum Beenden bestätigt." }).Count | Should -Be 1

            $patches = Get-TerminationPatch
            $patches.Count | Should -Be 1
            $patches[0].Kind | Should -Be 'Member'
            $patches[0].TenantId | Should -Be $script:Member.Id
            $patches[0].Api | Should -Be 'v1.0'
            $patches[0].Url | Should -Be "https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRelationships/$($orphan.id)"
            ($patches[0].Body | ConvertFrom-Json).status | Should -Be 'terminated'
            @(($patches[0].Body | ConvertFrom-Json).PSObject.Properties.Name) | Should -Be @('status')

            # Nur der eine Aufruf zum Beenden; die Rolle kam allein aus dem Token (keine PIM-Aufrufe, keine zweite Anmeldung).
            @(Get-WorldCall -World $script:World -Kind Member -Path '*roleManagement*').Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'CONNECT Member').Count | Should -Be 1

            # Prüfung nach dem Beenden: nur anhand der Snapshots der verbleibenden aktiven Beziehungen (tpl-b1 gewährt beide Rollen).
            $coverage = @($script:Logged | Where-Object { $_.Message -like 'member1.example.com: Nach dem Beenden von *' })
            $coverage.Count | Should -Be 1
            $coverage[0].Level | Should -Be 'INFO'
            $coverage[0].Message | Should -BeExactly (
                "member1.example.com: Nach dem Beenden von Beziehung $($orphan.id) (policyId 'deleted-template', Template (keines)) " +
                '(Prüfung anhand der Snapshots der verbleibenden aktiven Beziehungen, keine Abfrage der Rollenzuweisungen im Member): ' +
                "Rollen, die weiterhin über aktive Beziehungen gewährt werden: $script:TgaName, $script:RaName. Rollen, die entfallen sind: keine."
            )
            $coverageRead = @(Find-WorldEvent -World $script:World -Like 'GET Master /directory/tenantGovernance/governanceRelationships')
            $coverageRead[$coverageRead.Count - 1] | Should -BeGreaterThan @(Find-WorldEvent -World $script:World -Like 'PATCH Member /directory/tenantGovernance/governanceRelationships/*')[0]

            # Die Schlusszeile nennt Beenden, weil die Phase lief.
            @($script:Logged | Where-Object { $_.Message -ceq 'Phasen abgeschlossen: Abgleich, Requests, Annahme, Beenden. Ergebnis: 1 Ready.' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like 'Phase 1 und 2 abgeschlossen*' }).Count | Should -Be 0
        }

        It 'asks only after Member sign-in, request acceptance and verification, then terminates' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'deleted-template' | Out-Null
            $script:Answers.Enqueue($true)

            $null = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $question = @(Find-WorldEvent -World $script:World -Like 'QUESTION')
            $connect = @(Find-WorldEvent -World $script:World -Like 'CONNECT Member')
            $create = @(Find-WorldEvent -World $script:World -Like 'POST Master /directory/tenantGovernance/governanceRequests')
            $accept = @(Find-WorldEvent -World $script:World -Like 'PATCH Member /directory/tenantGovernance/governanceRequests/*')
            $verify = @(Find-WorldEvent -World $script:World -Like 'GET Master /directory/tenantGovernance/governanceRelationships')
            $terminate = @(Find-WorldEvent -World $script:World -Like 'PATCH Member /directory/tenantGovernance/governanceRelationships/*')

            $question.Count | Should -Be 1
            $terminate.Count | Should -Be 1
            $connect[0] | Should -BeLessThan $question[0]
            $create[0] | Should -BeLessThan $question[0]
            $accept[$accept.Count - 1] | Should -BeLessThan $terminate[0]
            # Zwischen dem letzten Anlegen und dem Beenden liegen Annahme und eine Prüfung im Master; nach dem Beenden folgt die Prüfung des Beendens.
            @($verify | Where-Object { $_ -gt $accept[$accept.Count - 1] -and $_ -lt $terminate[0] }).Count | Should -BeGreaterOrEqual 1
            @($verify | Where-Object { $_ -gt $terminate[0] }).Count | Should -BeGreaterOrEqual 1
        }

        It 'leaves a declined orphan as it is, still creates and accepts the requests, and counts nothing as terminated' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($false)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 0, 0, 0)
            $results[0].TerminationDeclined | Should -Be 1
            $results[0].Message | Should -Be 'Phase 2 abgeschlossen: Created 1, Renewed 0, Current 1, Pending 0, Orphans 1, Empty 0, Terminated 0, TerminationFailed 0, TerminationSkipped 0, TerminationDeclined 1.'
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation); Beenden: $script:RaName (Delegation)"
            $orphan.status | Should -Be 'active'
            (Get-TerminationPatch).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like "member1.example.com: Beziehung $($orphan.id) (policyId 'deleted-template', Template (keines)): Eingabe*Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv." }).Count | Should -Be 1
        }

        It 'terminates a confirmed relationship to an empty template (Empty), asking with the template name' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0))
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'tpl-b0' -Version 3 | Out-Null
            # Version 1 zum Template in Version 4: mit Rollen wäre die Beziehung Stale. Leer wird sie nie erneuert.
            $empty = Add-GrantingRelationship -PolicyId 'tpl-b2' -Version 1 -Role @('TGA', 'GA')
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(0, 2, 0, 1, 1, 0, 0)
            $results[0].Renewed | Should -Be 0
            $results[0].TerminationDeclined | Should -Be 0
            @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceRequests').Count | Should -Be 0
            $script:Asked.Count | Should -Be 1
            $script:Asked[0].Question | Should -BeLike "Beenden 1 von 1: Zum Beenden der Beziehung $($empty.id) die ersten 8 Zeichen der Beziehungs-ID eingeben*"
            $script:Asked[0].Detail | Should -Contain "Beenden 1 von 1: Beziehung (ID: $($empty.id)) mit dem Tenant member1.example.com (Tenant-ID: $($script:Member.Id)) — Grund: leeres Template Bnk-Tier2-01."
            $script:Asked[0].Detail | Should -Contain "Eine weitere aktive Beziehung gewährt ebenfalls: $script:TgaName; vollständig entfallen: $script:GaName."
            # Die Beziehung trägt die Rolle der Sitzung (Tenant Governance Administrator über Delegation): gleiche Zeilen wie bei einer verwaisten Beziehung.
            $script:Asked[0].Detail | Should -Contain "Hinweis: Diese Beziehung trägt die Rolle der aktuellen Sitzung ($script:TgaName, Delegation) und wird zuletzt beendet."
            $empty.status | Should -Be 'terminated'
            (Get-TerminationPatch).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "*Bnk-Tier2-01*Stale*" }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like "member1.example.com: Nach dem Beenden von Beziehung $($empty.id) (policyId 'tpl-b2', Template 'Bnk-Tier2-01') (Prüfung anhand der Snapshots*): Rollen, die weiterhin über aktive Beziehungen gewährt werden: $script:TgaName. Rollen, die entfallen sind: $script:GaName." }).Count | Should -Be 1
        }

        It 'sends no request and asks nothing for an empty template without a relationship' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0))
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 0, 0, 0, 0, 0)
            $posts = @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceRequests')
            $posts.Count | Should -Be 1
            @($posts | Where-Object { $_.Body -like '*tpl-b2*' }).Count | Should -Be 0
            $script:Asked.Count | Should -Be 0
            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            (Get-TerminationPatch).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like "*Template 'Bnk-Tier2-01' hat weder Rollenzuweisungen noch Anwendungen und keine Beziehung; es wird kein Request angelegt." }).Count | Should -Be 1
        }

        It 'prints the counter "Beenden n von m" once per line: as the counter of the line, never again in its text' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphans = Add-OrphanSet -Count 2
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($true)
            Mock Write-Log {
                $script:Logged.Add([pscustomobject]@{ Level = if ($Level) { $Level } else { 'INFO' }; Message = $Message; Counter = $Counter })
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Terminated | Should -Be 2
            $counted = @($script:Logged | Where-Object { $_.Counter -like 'Beenden *' })
            $counted.Count | Should -BeGreaterOrEqual 4
            @($counted | Where-Object { $_.Counter -eq 'Beenden 1 von 2' }).Count | Should -BeGreaterOrEqual 2
            @($counted | Where-Object { $_.Counter -eq 'Beenden 2 von 2' }).Count | Should -BeGreaterOrEqual 2
            @($counted | Where-Object { $_.Message -match 'Beenden \d+ von \d+' }) | Should -BeNullOrEmpty
            @($script:Logged | Where-Object { ([regex]::Matches([string] $_.Message, 'Beenden \d+ von \d+')).Count -gt 1 }) | Should -BeNullOrEmpty
            foreach ($orphan in $orphans) {
                @($counted | Where-Object { $_.Message -like "member1.example.com: Beende Beziehung $($orphan.id) *" }).Count | Should -Be 1
            }
        }

        It 'never offers OtherGroup, default, addOnTenant, other createdTypes or a relationship that is not active' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'tpl-a0' -Version 2 | Out-Null
            Add-GrantingRelationship -PolicyId 'default' -Version 1 | Out-Null
            Add-GrantingRelationship -PolicyId 'deleted-1' -CreatedType 'addOnTenant' | Out-Null
            Add-GrantingRelationship -PolicyId 'deleted-2' -CreatedType 'manual' | Out-Null
            Add-GrantingRelationship -PolicyId 'deleted-3' -Status 'terminated' | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $script:Asked.Count | Should -Be 0
            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            (Get-TerminationPatch).Count | Should -Be 0
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
        }

        It 'scans a group without any managed template and ends Ready with a WARNING that the group has no templates once the orphans are terminated' {
            $script:Master.PolicyTemplates.Clear()

            foreach ($template in @((New-RawTemplate -Name 'Atr-Tier0-01' -Id 'tpl-a0' -Version '2' -Roles 1), (New-RawTemplate -Name 'default' -Id 'default'))) {
                $script:Master.PolicyTemplates.Add($template)
            }

            # Die Beziehung zum Template der anderen Gruppe bleibt aktiv und gewährt beide Rollen weiter.
            Add-GrantingRelationship -PolicyId 'tpl-a0' -Version 2 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(0, 0, 1, 0, 1, 0, 0)
            $results[0].Message | Should -BeLike 'Phase 2 abgeschlossen: Die Tenant-Gruppe tenantGroupBank (Präfix Bnk) hat keine Templates; es wurde nichts angelegt. 1 Beziehung(en) beendet (*Terminated 1, TerminationFailed 0, TerminationSkipped 0).'
            $orphan.status | Should -Be 'terminated'
            @(Get-Warning | Where-Object { $_.Message -like 'member1.example.com: Die Tenant-Gruppe tenantGroupBank (Präfix Bnk) hat keine Templates; es wurde nichts angelegt.' }).Count | Should -Be 1
            @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceRequests').Count | Should -Be 0
        }

        It 'scans a group without managed templates after sign-in and keeps it Failed if nothing is confirmed' {
            $script:Master.PolicyTemplates.Clear()

            foreach ($template in @((New-RawTemplate -Name 'Atr-Tier0-01' -Id 'tpl-a0' -Version '2' -Roles 1), (New-RawTemplate -Name 'default' -Id 'default'))) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($false)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeLike 'Phase 2 unvollständig: Für die Tenant-Gruppe tenantGroupBank (Präfix Bnk) wurden keine Templates gefunden. Zuerst New-GovernancePolicyTemplate.ps1 ausführen.*'
            $results[0].Orphans | Should -Be 1
            $script:Asked.Count | Should -Be 1
            $orphan.status | Should -Be 'active'
            @(Find-WorldEvent -World $script:World -Like 'CONNECT Member').Count | Should -Be 1
        }

        It 'offers nothing and aborts before the first Member when the Master cannot read the templates, so that no relationship becomes an orphan' {
            Add-GrantingRelationship -PolicyId 'deleted-template' | Out-Null
            Add-TestFailure -Tenant $script:Master -Pattern 'governancePolicyTemplates' -Status 500 -Message 'Der Dienst ist nicht verfügbar.'

            { Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option } |
                Should -Throw -ExpectedMessage '*Der Lauf wurde vor dem ersten Member abgebrochen*Die Templates konnten nicht gelesen werden*'

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            (Get-TerminationPatch).Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'CONNECT Member').Count | Should -Be 0
        }

        It 'does not offer anything when the Master reports no template at all (also not default): an empty list is not a basis' {
            $script:Master.PolicyTemplates.Clear()
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $script:Asked.Count | Should -Be 0
            $orphan.status | Should -Be 'active'
            $results[0].Status | Should -Be 'Failed'
            @(Get-Warning | Where-Object { $_.Message -like 'member1.example.com: Der Master hat kein einziges Template geliefert (auch nicht default). Verwaiste und leere Beziehungen werden deshalb nicht zum Beenden angeboten.' }).Count | Should -Be 1
        }

        It 'uses Global Administrator with a WARNING for terminating when the delegated token holds it but not Relationship Administrator, and terminates with it' {
            $script:Member.DelegatedRoles = @('TGA', 'GA')
            # Der Snapshot der verbleibenden Beziehung nennt auch 'Tenant Governance Relationship Administrator': Die
            # Master-Sitzung kennt dessen Rollen-ID, und das Fehlen im Token (Claim wids) ist erkennbar.
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('TGA', 'GA', 'RA') | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template' -Role @('TGA', 'GA')
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation); Beenden: $script:GaName (Delegation)"
            $orphan.status | Should -Be 'terminated'
            @(Get-Warning | Where-Object { $_.Message -like "Rückfall auf 'Global Administrator' zum Beenden in 'member1.example.com': Das Token enthält 'Tenant Governance Relationship Administrator' nicht (Claim wids), aber 'Global Administrator'*" }).Count | Should -Be 1
            @(Get-Warning | Where-Object { $_.Message -like '*Rollen-ID von*nicht bekannt*' }).Count | Should -Be 0
        }

        It 'falls back to Global Administrator with a clear message when the Master session cannot resolve the ID of Relationship Administrator' {
            # Kein Template, kein Snapshot und keine PIM-Zuweisung des Master-Kontos nennt 'Tenant Governance Relationship Administrator'.
            $script:Member.DelegatedRoles = @('TGA', 'GA')
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('TGA', 'GA') | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template' -Role @('TGA', 'GA')
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation); Beenden: $script:GaName (Delegation)"
            $orphan.status | Should -Be 'terminated'
            $unknown = @(Get-Warning | Where-Object { $_.Message -like "member1.example.com: Die Rollen-ID von 'Tenant Governance Relationship Administrator' ist aus den Abfragen der Master-Sitzung nicht bekannt*" })
            $unknown.Count | Should -Be 1
            $unknown[0].Message | Should -BeLike "*(kein Template, kein Snapshot einer Beziehung und keine PIM-Zuweisung des Master-Kontos nennt die Rolle); ob das Token sie enthält (Claim wids), lässt sich daher nicht prüfen. Zum Beenden wird ersatzweise 'Global Administrator' aus dem Token verwendet."
            @(Get-Warning | Where-Object { $_.Message -like "Rückfall auf 'Global Administrator' zum Beenden in 'member1.example.com': Die Rollen-ID von 'Tenant Governance Relationship Administrator' ist nicht bekannt; das Token enthält 'Global Administrator' (Claim wids).*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
        }

        It 'uses Relationship Administrator from the token without a fallback WARNING' {
            $script:Member.DelegatedRoles = @('TGA', 'RA')
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation); Beenden: $script:RaName (Delegation)"
            $orphan.status | Should -Be 'terminated'
            @(Get-Warning | Where-Object { $_.Message -like '*Rückfall*' -or $_.Message -like '*Rollen-ID von*' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -like "Rolle zum Beenden über Delegation im Token: '$($script:RaName)' (Claim wids)*" }).Count | Should -Be 1
        }

        It 'prefers Relationship Administrator when the token holds it and Global Administrator' {
            $script:Member.DelegatedRoles = @('GA', 'RA', 'TGA')
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('TGA', 'GA', 'RA') | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template' -Role @()
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation); Beenden: $script:RaName (Delegation)"
            $orphan.status | Should -Be 'terminated'
            @(Get-Warning | Where-Object { $_.Message -like '*Rückfall*' -or $_.Message -like '*Rollen-ID von*' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Kind Member -Path '*roleManagement*').Count | Should -Be 0
        }

        It 'keeps the Member Ready and counts candidates as skipped when the delegated token lacks both termination roles' {
            $script:Member.DelegatedRoles = @('TGA')
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 0, 0, 1)
            $results[0].Message | Should -BeLike '*Phase 2 abgeschlossen:*TerminationSkipped 1*'
            $orphan.status | Should -Be 'active'
            (Get-TerminationPatch).Count | Should -Be 0
            # Die Requests laufen unverändert: ein Request angelegt und angenommen, die Beziehung im Master aktiv.
            @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceRequests').Count | Should -Be 1
            @($script:Master.NewRelationships | ForEach-Object { $_.Item.status }) | Should -Be @('active')
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation)"
        }

        It 'keeps the Member Ready and counts candidates as skipped when the optional scope is missing' {
            $script:Member.Scopes = [string[]] $script:MemberRequiredScopes
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 0, 0, 1)
            $results[0].Message | Should -BeLike '*Phase 2 abgeschlossen:*TerminationSkipped 1*'
            $orphan.status | Should -Be 'active'
            (Get-TerminationPatch).Count | Should -Be 0
            @($script:Master.NewRelationships | ForEach-Object { $_.Item.status }) | Should -Be @('active')
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Voraussetzung zum Beenden nicht erfüllt im Tenant 'member1.example.com'*TenantGovernance-Relationship.ReadWrite.All*TerminationSkipped = 1*" }).Count | Should -Be 1
        }

        It 'reproduces the live run: delegated token with Global Administrator only, one missing scope, two orphans -> one prerequisite message, no question, Ready with TerminationSkipped 2' {
            $script:Member.DelegatedRoles = @('GA')
            $script:Member.Scopes = [string[]] $script:MemberRequiredScopes
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('GA') | Out-Null
            $first = Add-GrantingRelationship -PolicyId 'deleted-1' -Role @('GA')
            $second = Add-GrantingRelationship -PolicyId 'deleted-2' -Role @('GA')
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 2, 0, 0, 0, 2)
            $results[0].Message | Should -Be 'Phase 2 abgeschlossen: Created 1, Renewed 0, Current 1, Pending 0, Orphans 2, Empty 0, Terminated 0, TerminationFailed 0, TerminationSkipped 2.'
            $results[0].RoleUsed | Should -Be "$script:GaName (Delegation)"
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            $first.status | Should -Be 'active'
            $second.status | Should -Be 'active'
            $prerequisite = @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Voraussetzung zum Beenden nicht erfüllt*' })
            $prerequisite.Count | Should -Be 1
            $prerequisite[0].Message | Should -BeLike "Voraussetzung zum Beenden nicht erfüllt im Tenant 'member1.example.com' ($($script:Member.Id)) für das Konto '*': Es fehlt: Berechtigung TenantGovernance-Relationship.ReadWrite.All im Token*(Ergebnis: TerminationSkipped = 2). Angeboten worden wären: $($first.id) (Orphan, policyId 'deleted-1', Template (keines)); $($second.id) (Orphan, policyId 'deleted-2', Template (keines))."
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
            @(Get-Warning | Where-Object { $_.Message -like "Rückfall auf 'Global Administrator'*" }).Count | Should -Be 1
        }

        It 'terminates with Global Administrator from the token when the Member role already used that fallback: the WARNING appears once and nothing fails' {
            $script:Member.DelegatedRoles = @('GA')
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('GA') | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-1' -Role @('GA')
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 1, 0, 0)
            $results[0].RoleUsed | Should -Be "$script:GaName (Delegation); Beenden: $script:GaName (Delegation)"
            $script:Asked.Count | Should -Be 1
            (Get-TerminationPatch).Count | Should -Be 1
            $orphan.status | Should -Be 'terminated'
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
            @(Get-Warning | Where-Object { $_.Message -like "Rückfall auf 'Global Administrator'*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like '*keine Methode*' -or $_.Message -like '*does not contain a method*' }).Count | Should -Be 0
        }

        It 'marks a refused PATCH as failed, logs status, error.code and error.message, does not fall back to beta, and keeps the accepted requests' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)
            Add-TestFailure -Tenant $script:Member -Pattern '/governanceRelationships/' -Method PATCH -Status 400 -Message 'Die Beziehung kann nicht beendet werden.'

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 0, 1, 0)
            $results[0].Message | Should -BeLike "Phase 2 unvollständig: Das Beenden ist für 1 Beziehung(en) fehlgeschlagen: $($orphan.id) (PATCH abgelehnt: HTTP 400, error.code='InjectedFailure', error.message='Die Beziehung kann nicht beendet werden.*') *"
            $orphan.status | Should -Be 'active'
            $patches = Get-TerminationPatch
            $patches.Count | Should -Be 1
            @($patches | Where-Object { $_.Api -eq 'beta' }).Count | Should -Be 0
            @(Get-Warning | Where-Object { $_.Message -like "member1.example.com: Beziehung $($orphan.id) (policyId 'deleted-template', Template (keines)): Antwort*Ergebnis: fehlgeschlagen (kein Rückfall auf beta: PATCH abgelehnt: HTTP 400, error.code='InjectedFailure'*" }).Count | Should -Be 1
            @($script:Master.NewRelationships | ForEach-Object { $_.Item.status }) | Should -Be @('active')
        }

        It 'fails the termination when the Master still shows the relationship as active after the timeout (propagation), and sleeps with backoff meanwhile' {
            $script:Member.TerminationLagReads = 1000
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)
            $option = @{} + $script:Option
            $option.TimeoutMinutes = 1

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $option

            $results[0].Status | Should -Be 'Failed'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 0, 1, 0)
            $results[0].Message | Should -BeLike "*$($orphan.id) (PATCH gesendet, aber die Beziehung ist nach 60 Sekunden im Master noch aktiv (Propagation-Timeout)*"
            (Get-TerminationPatch).Count | Should -Be 1
            @($script:World.Sleeps | Select-Object -Last 5) | Should -Be @(2, 4, 8, 16, 30)
        }

        It 'keeps the Member Ready and counts the relationship as skipped when the self-lock guard blocks it' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('TGA') | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template' -Role @('TGA', 'RA')
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 0, 0, 1)
            $results[0].Message | Should -BeLike '*Phase 2 abgeschlossen:*TerminationSkipped 1*'
            $orphan.status | Should -Be 'active'
            (Get-TerminationPatch).Count | Should -Be 0
        }

        It 'counts a relationship created in this run as remaining: it keeps the roles, so the orphan can go' {
            # Das Template tpl-b0 gewährt beide Rollen; die in diesem Lauf angelegte Beziehung ist dann die verbleibende.
            $roleTemplates = @(
                [pscustomobject]@{ id = $script:TgaId; name = $script:TgaName }
                [pscustomobject]@{ id = $script:RaId; name = $script:RaName }
            )
            $script:Bank0.delegatedAdministrationRoleAssignments = @([pscustomobject]@{ groupDisplayName = 'GDAP-Master'; roleTemplates = $roleTemplates; group = [pscustomobject]@{ id = [guid]::NewGuid().ToString() } })
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @() | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template' -Role @('TGA', 'RA')
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 1, 0, 1, 0, 0)
            $orphan.status | Should -Be 'terminated'
        }

        It 'terminates the relationships that grant none of the roles first and the carrier of the roles last, one at a time' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('TGA', 'RA') | Out-Null
            $carrier = Add-GrantingRelationship -PolicyId 'deleted-carrier' -Role @('TGA', 'RA')
            $plain = Add-GrantingRelationship -PolicyId 'deleted-plain' -Role @()
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 2, 0, 2, 0, 0)
            $patchedIds = @(Get-TerminationPatch | ForEach-Object { $_.Path -replace '^.*/', '' })
            $patchedIds | Should -Be @($plain.id, $carrier.id)
            # Gefragt wird in der Reihenfolge der Beziehungen im Master, beendet in der Reihenfolge des Schutzes.
            @($script:Asked | ForEach-Object { $_.ExpectedInput }) | Should -Be @($carrier.id.Substring(0, 8), $plain.id.Substring(0, 8))
        }

        It 'terminates nothing and keeps the Member Failed when the requests could not be created, accepted or verified' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)
            Add-TestFailure -Tenant $script:Master -Pattern '/governanceRequests' -Method POST -Status 500 -Message 'Der Dienst ist nicht verfügbar.'

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 1
            $results[0].Message | Should -BeLike '*Request für das Template* (Created 0,*TerminationSkipped 1)'
            $orphan.status | Should -Be 'active'
            (Get-TerminationPatch).Count | Should -Be 0
            # Auch die Beziehung steht im Log, mit ID, policyId und Template.
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "*Phase 2 meldet Probleme*TerminationSkipped = 1*deleted-template*" }).Count | Should -Be 1
        }

        It 'reads the templates again after a Yes: an Empty relationship whose template has roles now is not terminated and counts as skipped' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0))
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'tpl-b0' -Version 3 | Out-Null
            $empty = Add-GrantingRelationship -PolicyId 'tpl-b2' -Version 1
            $script:Answers.Enqueue($true)
            $script:AfterAnswer = {
                for ($index = 0; $index -lt $script:Master.PolicyTemplates.Count; $index++) {
                    if ($script:Master.PolicyTemplates[$index].id -eq 'tpl-b2') {
                        $script:Master.PolicyTemplates[$index] = New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '5' -Roles 1
                    }
                }
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            # Kein Fehlschlag: Es wurde nichts gesendet; die geänderte Lage zählt als TerminationSkipped (Status bleibt Ready).
            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 1
            $results[0].Message | Should -BeLike '*TerminationSkipped 1*'
            $empty.status | Should -Be 'active'
            (Get-TerminationPatch).Count | Should -Be 0
            $pattern = "member1.example.com: Beziehung $($empty.id) (policyId 'tpl-b2', Template 'Bnk-Tier2-01'): Antwort*Ergebnis: übersprungen (Nach dem erneuten Lesen der Templates im Master ist die Beziehung kein Fall 'Empty' mehr*"
            @(Get-Warning | Where-Object { $_.Message -like $pattern }).Count | Should -Be 1
            # Die Templates wurden zweimal in der Master-Sitzung gelesen: bei der Ermittlung und nach dem Ja vor dem Beenden.
            @(Get-WorldCall -World $script:World -Kind Master -Path '*governancePolicyTemplates*').Count | Should -Be 2
        }

        It 'reads the templates again for every confirmed relationship: the Orphan is terminated, the Empty one that has roles now is not' {
            $script:Master.PolicyTemplates.Add((New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0))
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'tpl-b0' -Version 3 | Out-Null
            $empty = Add-GrantingRelationship -PolicyId 'tpl-b2' -Version 1
            $orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($true)
            $script:AfterAnswer = {
                for ($index = 0; $index -lt $script:Master.PolicyTemplates.Count; $index++) {
                    if ($script:Master.PolicyTemplates[$index].id -eq 'tpl-b2') {
                        $script:Master.PolicyTemplates[$index] = New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '5' -Roles 1
                    }
                }
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $script:Asked.Count | Should -Be 2
            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 1
            $orphan.status | Should -Be 'terminated'
            $empty.status | Should -Be 'active'
            @(Get-TerminationPatch | ForEach-Object { $_.Path -replace '^.*/', '' }) | Should -Be @($orphan.id)
            # Einmal bei der Ermittlung, dann je bestätigter Beziehung einmal vor ihrem PATCH.
            @(Get-WorldCall -World $script:World -Kind Master -Path '*governancePolicyTemplates*').Count | Should -Be 3
        }

        It 'does not read the templates again when nothing was confirmed: the re-read belongs to a confirmed termination only' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'deleted-template' | Out-Null
            $script:Answers.Enqueue($false)

            $null = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            @(Get-WorldCall -World $script:World -Kind Master -Path '*governancePolicyTemplates*').Count | Should -Be 1
        }

        It 'counts terminated and failed relationships for two orphans, one of them declined' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $first = Add-GrantingRelationship -PolicyId 'deleted-1'
            $second = Add-GrantingRelationship -PolicyId 'deleted-2'
            $script:Answers.Enqueue($true)
            $script:Answers.Enqueue($false)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 2, 0, 1, 0, 0)
            $results[0].TerminationDeclined | Should -Be 1
            $first.status | Should -Be 'terminated'
            $second.status | Should -Be 'active'
            $results[0].Message | Should -Be 'Phase 2 abgeschlossen: Created 1, Renewed 0, Current 1, Pending 0, Orphans 2, Empty 0, Terminated 1, TerminationFailed 0, TerminationSkipped 0, TerminationDeclined 1.'
        }

        # Listen mit null, einem und mehreren Einträgen in jedem Zweig der Phase BEENDEN: Kein Einzelwert darf als Liste
        # dienen (.Add(), +=, .Count oder Index); ein einzelner Eintrag als [string] führte im Live-Lauf zum Abbruch.
        It 'no candidate at all: no BEENDEN phase, no prerequisite message and nothing skipped, even without the scope and with Global Administrator only' {
            $script:Member.DelegatedRoles = @('GA')
            $script:Member.Scopes = [string[]] $script:MemberRequiredScopes
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('GA') | Out-Null
            $script:PhaseTitles = [System.Collections.Generic.List[string]]::new()
            Mock Write-Phase { $script:PhaseTitles.Add($Title) }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, 0, 0, 0, 0, 0)
            $results[0].Message | Should -Be 'Phase 2 abgeschlossen: Created 1, Renewed 0, Current 1, Pending 0, Orphans 0, Empty 0.'
            $script:PhaseTitles.Count | Should -BeGreaterThan 0
            $script:PhaseTitles | Should -Not -Contain 'BEENDEN'
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            @(Get-Warning | Where-Object { $_.Message -like '*Voraussetzung zum Beenden*' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
        }

        It 'prerequisite missing (<Label>, <Count> candidate(s)): one message with <Reasons> reason(s) lists every candidate, nothing is asked, the Member stays Ready' -ForEach @(
            @{ Label = 'scope'; Count = 1; Roles = @('GA'); Scope = $false; RoleMissing = $false; Reasons = 1 }
            @{ Label = 'scope'; Count = 3; Roles = @('GA'); Scope = $false; RoleMissing = $false; Reasons = 1 }
            @{ Label = 'role'; Count = 1; Roles = @('TGA'); Scope = $true; RoleMissing = $true; Reasons = 1 }
            @{ Label = 'role'; Count = 3; Roles = @('TGA'); Scope = $true; RoleMissing = $true; Reasons = 1 }
            @{ Label = 'scope and role'; Count = 1; Roles = @('TGA'); Scope = $false; RoleMissing = $true; Reasons = 2 }
            @{ Label = 'scope and role'; Count = 3; Roles = @('TGA'); Scope = $false; RoleMissing = $true; Reasons = 2 }
        ) {
            $script:Member.DelegatedRoles = $Roles

            if (-not $Scope) {
                $script:Member.Scopes = [string[]] $script:MemberRequiredScopes
            }

            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 -Role @('TGA', 'RA', 'GA') | Out-Null
            $orphans = Add-OrphanSet -Count $Count

            foreach ($orphan in $orphans) {
                $script:Answers.Enqueue($true)
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, $Count, 0, 0, 0, $Count)
            $results[0].Message | Should -BeLike "*Phase 2 abgeschlossen:*Orphans $Count,*TerminationSkipped $Count."
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            @($orphans | Where-Object { $_.status -ne 'active' }).Count | Should -Be 0
            # Eigener Name: PowerShell unterscheidet nicht zwischen $reasons und dem -ForEach-Wert $Reasons.
            $expectedReasons = [System.Collections.Generic.List[string]]::new()

            if (-not $Scope) {
                $expectedReasons.Add("Berechtigung $($script:TerminationScope) im Token (Voraussetzung; die Administratoreinwilligung wird vorab durch Atruvia bereitgestellt)")
            }

            if ($RoleMissing) {
                $expectedReasons.Add("Rolle '$($script:RaName)' (ersatzweise '$($script:GaName)'; '$($script:TgaName)' genügt nicht) im Token (Claim wids)")
            }

            $expectedReasons.Count | Should -Be $Reasons
            $prerequisite = @(Get-Warning | Where-Object { $_.Message -like '*Voraussetzung zum Beenden nicht erfüllt*' })
            $prerequisite.Count | Should -Be 1
            $prerequisite[0].Message | Should -BeLike (
                "Voraussetzung zum Beenden nicht erfüllt im Tenant 'member1.example.com' ($($script:Member.Id)) für das Konto '*': " +
                "Es fehlt: $($expectedReasons -join '; '). Es wird nichts gefragt und nichts beendet (Ergebnis: TerminationSkipped = $Count). " +
                "Angeboten worden wären: $(Get-CandidateListText -Relationship $orphans)."
            )
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
        }

        It 'Phase 2 problem (<Count> candidate(s)): one message lists every candidate, nothing is asked and all are skipped' -ForEach @(@{ Count = 1 }, @{ Count = 3 }) {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphans = Add-OrphanSet -Count $Count
            Add-TestFailure -Tenant $script:Master -Pattern '/governanceRequests' -Method POST -Status 500 -Message 'Der Dienst ist nicht verfügbar.'

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be $Count
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            $warning = @(Get-Warning | Where-Object { $_.Message -like '*Phase 2 meldet Probleme*' })
            $warning.Count | Should -Be 1
            $warning[0].Message | Should -BeLike "member1.example.com: Phase 2 meldet Probleme*(TerminationSkipped = $Count): $(Get-CandidateListText -Relationship $orphans)."
        }

        It 'Master re-read fails in BEENDEN (<Count> candidate(s)): one message lists every candidate, nothing is asked and all are skipped' -ForEach @(@{ Count = 1 }, @{ Count = 3 }) {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphans = Add-OrphanSet -Count $Count
            # Erst ab der Phase BEENDEN lehnt der Master das Lesen der Beziehungen ab; Abgleich, Annahme und Prüfung laufen.
            Mock Write-Phase {
                if ($Title -eq 'BEENDEN') {
                    Add-TestFailure -Tenant $script:Master -Pattern '/governanceRelationships' -Method GET -Status 400 -Message 'Die Abfrage ist ungültig.'
                }
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, $Count, 0, 0, 0, $Count)
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            $warning = @(Get-Warning | Where-Object { $_.Message -like '*nicht erneut gelesen werden*' })
            $warning.Count | Should -Be 1
            $warning[0].Message | Should -BeLike (
                'member1.example.com: Die aktiven Beziehungen konnten in der Phase BEENDEN im Master nicht erneut gelesen werden (*); ' +
                "es wird nichts gefragt und nichts beendet (TerminationSkipped = $Count): $(Get-CandidateListText -Relationship $orphans)."
            )
        }

        It 'nothing left after the re-read in BEENDEN (<Count> candidate(s) found before): one info line, nothing is asked or skipped' -ForEach @(@{ Count = 1 }, @{ Count = 3 }) {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $script:Orphans = Add-OrphanSet -Count $Count
            # Zwischen Abgleich und Phase BEENDEN beendet jemand anderes die Beziehungen.
            Mock Write-Phase {
                if ($Title -eq 'BEENDEN') {
                    foreach ($orphan in $script:Orphans) {
                        $orphan.status = 'terminated'
                    }
                }
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, $Count, 0, 0, 0, 0)
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Message -eq 'member1.example.com: Nach dem erneuten Lesen der aktiven Beziehungen liegt keine zu beendende Beziehung (Orphan oder Empty) mehr vor.' }).Count | Should -Be 1
            @(Get-Warning | Where-Object { $_.Message -like '*Voraussetzung zum Beenden*' }).Count | Should -Be 0
        }

        It '-WhatIf (<Count> candidate(s)): lists one question per candidate, asks nothing and sends nothing' -ForEach @(@{ Count = 1 }, @{ Count = 3 }) {
            $script:PromptMode = 'WhatIf'
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphans = Add-OrphanSet -Count $Count

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option -PlanOnly

            $results[0].Status | Should -Be 'Planned'
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 0
            $script:Asked.Count | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $lines = @($script:Logged | ForEach-Object { $_.Message })

            for ($number = 1; $number -le $Count; $number++) {
                $id = $orphans[$number - 1].id
                @($lines | Where-Object { $_ -like "WhatIf: member1.example.com: Beenden $number von ${Count}: Zum Beenden der Beziehung $id die ersten 8 Zeichen*" }).Count | Should -Be 1
                @($lines | Where-Object { $_ -like "WhatIf: member1.example.com: Beenden $number von ${Count}: Beziehung (ID: $id)*" }).Count | Should -Be 1
            }

            @($lines | Where-Object { $_ -like "WhatIf: member1.example.com: $Count Frage(n) zum Beenden aufgelistet;*" }).Count | Should -Be 1
        }

        It '<Mode> (<Count> candidate(s)): one WARNING lists every candidate, nothing is asked, terminated or skipped' -ForEach @(
            @{ Mode = 'ConfirmOff'; Count = 1; Reason = 'Mit -Confirm:$false wird nicht nachgefragt' }
            @{ Mode = 'ConfirmOff'; Count = 3; Reason = 'Mit -Confirm:$false wird nicht nachgefragt' }
            @{ Mode = 'NonInteractive'; Count = 1; Reason = 'Die Sitzung ist nicht interaktiv; es wird nicht nachgefragt' }
            @{ Mode = 'NonInteractive'; Count = 3; Reason = 'Die Sitzung ist nicht interaktiv; es wird nicht nachgefragt' }
        ) {
            $script:PromptMode = $Mode
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphans = Add-OrphanSet -Count $Count

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, $Count, 0, 0, 0, 0)
            $script:Asked.Count | Should -Be 0
            (Get-TerminationPatch).Count | Should -Be 0
            $warning = @(Get-Warning | Where-Object { $_.Message -like '*zum Beenden festgestellt*' })
            $warning.Count | Should -Be 1
            $warning[0].Message | Should -BeExactly (
                "member1.example.com: Es wurden $Count verwaiste oder leere Beziehung(en) zum Beenden festgestellt: " +
                "$(Get-CandidateListText -Relationship $orphans). $Reason, und nichts wird beendet."
            )
        }

        It 'asks each of <Count> candidate(s) separately and <Outcome>' -ForEach @(
            @{ Count = 1; Answer = $true; Outcome = 'terminates every confirmed one' }
            @{ Count = 3; Answer = $true; Outcome = 'terminates every confirmed one' }
            @{ Count = 1; Answer = $false; Outcome = 'keeps every declined one' }
            @{ Count = 3; Answer = $false; Outcome = 'keeps every declined one' }
        ) {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $orphans = Add-OrphanSet -Count $Count

            foreach ($orphan in $orphans) {
                $script:Answers.Enqueue($Answer)
            }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $expectedTerminated = if ($Answer) { $Count } else { 0 }
            $expectedStatus = if ($Answer) { 'terminated' } else { 'active' }
            $results[0].Status | Should -Be 'Ready'
            Get-TerminationCount -Result $results[0] | Should -Be @(1, 1, $Count, 0, $expectedTerminated, 0, 0)
            $script:Asked.Count | Should -Be $Count
            (Get-TerminationPatch).Count | Should -Be $expectedTerminated

            for ($number = 1; $number -le $Count; $number++) {
                $orphan = $orphans[$number - 1]
                $asked = $script:Asked[$number - 1]
                $asked.Question | Should -BeLike "Beenden $number von ${Count}: Zum Beenden der Beziehung $($orphan.id) die ersten 8 Zeichen*"
                $asked.ExpectedInput | Should -BeExactly $orphan.id.Substring(0, 8)
                $asked.Detail.Count | Should -BeGreaterThan 1
                $asked.Detail[0] | Should -BeLike "Beenden $number von ${Count}: Beziehung (ID: $($orphan.id)) mit dem Tenant member1.example.com*"
                $orphan.status | Should -Be $expectedStatus
            }

            $answerLine = if ($Answer) { '*Antwort: Ja, Ergebnis: zum Beenden bestätigt.' } else { '*Antwort: Nein, Ergebnis: nicht beendet; die Beziehung bleibt aktiv.' }
            @($script:Logged | Where-Object { $_.Message -like $answerLine }).Count | Should -Be $Count
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
        }

        It 'handles a question with exactly one detail line and one box row (a single line is not indexed character by character)' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            $null = Add-OrphanSet -Count 1
            Mock Get-TerminationPromptContext {
                [pscustomobject]@{
                    ExpectedInput      = ([string] $Candidate.Id).Substring(0, 8)
                    Prompt             = "Beenden $Position von ${Total}: Eingabe"
                    Detail             = "Beenden $Position von ${Total}: eine einzige Zeile"
                    BoxRows            = [pscustomobject]@{ Label = 'Grund'; Text = 'eine einzige Zeile'; Color = '' }
                    IsLastRelationship = $false
                    IsCarrier          = $false
                    SharedRoles        = @()
                }
            }
            $script:Answers.Enqueue($false)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $script:Asked.Count | Should -Be 1
            @($script:Asked[0].Detail) | Should -Be @('Beenden 1 von 1: eine einzige Zeile')
            @($script:Logged | Where-Object { $_.Message -eq 'member1.example.com: Beenden 1 von 1: eine einzige Zeile' }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -eq 'member1.example.com: B' }).Count | Should -Be 0
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
        }

        It 'puts no token in any log line, message or result' {
            Add-GrantingRelationship -PolicyId 'tpl-b1' -Version 5 | Out-Null
            Add-GrantingRelationship -PolicyId 'deleted-template' | Out-Null
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $tokenValues = @($script:World.Engine.Tokens.Values | ForEach-Object { $_.Token })
            $tokenValues.Count | Should -BeGreaterThan 0
            $everything = (@($script:Logged | ForEach-Object { $_.Message }) + @($script:Asked | ForEach-Object { $_.Question }) + @($results | ConvertTo-Json -Depth 6)) -join "`n"

            foreach ($tokenValue in $tokenValues) {
                $everything.Contains([string] $tokenValue) | Should -BeFalse
            }

            $everything | Should -Not -Match 'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.'
            $everything | Should -Not -Match '(?i)Bearer\s+[A-Za-z0-9]'
        }
    }

    Context 'termination without a question: -WhatIf, -Confirm:$false, and a session that is not interactive' {
        BeforeAll {
            function Add-GrantingRelationship {
                param(
                    [Parameter(Mandatory)]
                    [string] $PolicyId,

                    [object] $Version = 1,

                    [string[]] $Role = @('TGA', 'RA')
                )

                $roleTemplates = @(
                    foreach ($key in $Role) {
                        $definition = Get-TestRole -Key $key
                        [pscustomobject]@{ id = $definition.Id; name = $definition.Name }
                    }
                )

                return Add-TestRelationship -Master $script:Master -Member $script:Member -PolicyId $PolicyId -Version $Version -CreatedType 'approvedByAdmin' -RoleTemplate $roleTemplates
            }
        }

        BeforeEach {
            Mock Write-Log $script:LogMock
            Mock Read-TerminationAnswer { throw 'Es darf nichts gefragt werden.' }
            $script:Bank0 = New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 1

            foreach ($template in @($script:Bank0, (New-RawTemplate -Name 'default' -Id 'default'))) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $groups = @{ tenantGroupBank = @('member1.example.com') }
            $script:Option = @{ ConfigurationPath = (New-TestConfiguration -Master 'master.example.com' -Group $groups) }
            $memberOption = @{ Delegated = $true; DelegatedRoles = @('TGA', 'RA'); Scopes = [string[]] ($script:MemberRequiredScopes + $script:TerminationScope) }
            $script:Member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Option $memberOption
            Add-GrantingRelationship -PolicyId 'tpl-b0' -Version 3 | Out-Null
            $script:Orphan = Add-GrantingRelationship -PolicyId 'deleted-template'
        }

        It 'with -Confirm:$false asks nothing, terminates nothing and warns that orphaned relationships were found' {
            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $results[0].Orphans | Should -Be 1
            $script:Orphan.status | Should -Be 'active'
            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRelationships/*').Count | Should -Be 0
            $warnings = @($script:Logged | Where-Object { $_.Level -eq 'WARN' } | ForEach-Object { $_.Message })
            @($warnings | Where-Object { $_ -like "member1.example.com: Es wurden 1 verwaiste oder leere Beziehung(en) zum Beenden festgestellt:*Mit -Confirm:`$false wird nicht nachgefragt, und nichts wird beendet." }).Count | Should -Be 1
            $results[0].RoleUsed | Should -Be "$script:TgaName (Delegation)"
        }

        It 'in a session that is not interactive asks nothing either and terminates nothing' {
            Mock Get-TerminationPromptMode { 'NonInteractive' }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Terminated | Should -Be 0
            $script:Orphan.status | Should -Be 'active'
            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like '*Die Sitzung ist nicht interaktiv; es wird nicht nachgefragt, und nichts wird beendet.' }).Count | Should -Be 1
        }

        It 'under -WhatIf only lists the question: nothing is asked, sent or terminated' {
            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option -PlanOnly

            Should -Invoke Read-TerminationAnswer -Times 0 -Exactly
            $script:Orphan.status | Should -Be 'active'
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $lines = @($script:Logged | ForEach-Object { $_.Message })
            @($lines | Where-Object { $_ -like "WhatIf: member1.example.com: Beenden 1 von 1: Zum Beenden der Beziehung $($script:Orphan.id) die ersten 8 Zeichen der Beziehungs-ID eingeben*" }).Count | Should -Be 1
            @($lines | Where-Object { $_ -like 'WhatIf: member1.example.com: 1 Frage(n) zum Beenden aufgelistet; es wird nichts gefragt*' }).Count | Should -Be 1
        }
    }

    Context 'termination with a Member account that has a user object (PIM): late role activation needs a fresh sign-in' {
        BeforeEach {
            Mock Write-Log $script:LogMock
            $script:PromptMode = 'Ask'
            $script:Answers = [System.Collections.Generic.Queue[object]]::new()
            $script:Asked = [System.Collections.Generic.List[object]]::new()
            Mock Get-TerminationPromptMode { $script:PromptMode }
            Mock Read-TerminationAnswer {
                $script:Asked.Add([pscustomobject]@{ Question = $Prompt; ExpectedInput = $ExpectedInput; Detail = @($Detail) })
                $script:World.Events.Add('QUESTION')

                if ($script:Answers.Count -gt 0) {
                    $answer = $script:Answers.Dequeue()

                    if ($answer -is [bool]) {
                        if ($answer) {
                            return $ExpectedInput
                        }

                        return ''
                    }

                    return $answer
                }

                return ''
            }
            $script:Bank0 = New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 1

            foreach ($template in @($script:Bank0, (New-RawTemplate -Name 'default' -Id 'default'))) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $groups = @{ tenantGroupBank = @('member1.example.com') }
            $script:Option = @{ ConfigurationPath = (New-TestConfiguration -Master 'master.example.com' -Group $groups) }
            $script:ScopesWithTermination = [string[]] ($script:MemberRequiredScopes + $script:TerminationScope)
        }

        It 'activates Tenant Governance Administrator and Relationship Administrator, uses fresh tokens and terminates after verification' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA', 'RA') -Option @{ Scopes = $script:ScopesWithTermination }
            $orphan = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-template' -Version 1 -CreatedType 'approvedByAdmin'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].TerminationFailed | Should -Be 0
            $results[0].RoleUsed | Should -Be "$script:TgaName; Beenden: $script:RaName"
            $results[0].RoleActivated | Should -BeTrue
            $orphan.status | Should -Be 'terminated'

            $activations = @(Get-WorldCall -World $script:World -Kind Member -Method POST -Path '*roleAssignmentScheduleRequests' | ForEach-Object { ($_.Body | ConvertFrom-Json).roleDefinitionId })
            $activations | Should -Be @($script:TgaId, $script:RaId)
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 2
            @(Find-WorldEvent -World $script:World -Like 'CONNECT Member').Count | Should -Be 1

            $secondSignIns = @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member')
            $lastActivation = @(Find-WorldEvent -World $script:World -Like 'POST Member /roleManagement/directory/roleAssignmentScheduleRequests')
            $lastActivation[$lastActivation.Count - 1] | Should -BeLessThan $secondSignIns[-1]
            $terminate = @(Find-WorldEvent -World $script:World -Like 'PATCH Member /directory/tenantGovernance/governanceRelationships/*')
            $terminate.Count | Should -Be 1
            $secondSignIns[-1] | Should -BeLessThan $terminate[0]

            # Tenant Governance Administrator wird zu Beginn des Members für Requests und Annahme aktiviert. Die Rolle zum
            # Beenden folgt erst nach der richtig getippten Bestätigung, mit genau einer Anmeldung in der Phase BEENDEN,
            # deren Token beide Rollen trägt.
            $question = @(Find-WorldEvent -World $script:World -Like 'QUESTION')
            $question.Count | Should -Be 1
            $lastActivation.Count | Should -Be 2
            $lastActivation[0] | Should -BeLessThan $question[0]
            $lastActivation[1] | Should -BeGreaterThan $question[0]
            @($secondSignIns | Where-Object { $_ -gt $question[0] }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Message -like "*Rolle zum Beenden '$($script:RaName)'*erst nach der ersten richtig getippten Bestätigung. Vorher wird nichts aktiviert." }).Count | Should -Be 1
        }

        It 'keeps the Member Ready and skips termination if the fresh sign-in for its role fails' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Eligible @('RA') -Option @{ Scopes = $script:ScopesWithTermination; SecondSignIn = 'NoToken' }
            $orphan = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-template' -Version 1 -CreatedType 'approvedByAdmin'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Created | Should -Be 1
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 1
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].RoleActivated | Should -BeTrue
            $results[0].Message | Should -BeLike '*Phase 2 abgeschlossen:*TerminationSkipped 1*'
            $orphan.status | Should -Be 'active'
            $activations = @(Get-WorldCall -World $script:World -Kind Member -Method POST -Path '*roleAssignmentScheduleRequests' | ForEach-Object { ($_.Body | ConvertFrom-Json).roleDefinitionId })
            $activations | Should -Be @($script:RaId)
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 1
            @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRelationships/*').Count | Should -Be 0
        }

        It 'activates nothing for terminating when the answer is No or a wrong prefix (<Label>): only Tenant Governance Administrator is activated' -ForEach @(
            @{ Label = 'Nein'; Answer = $false }
            @{ Label = 'falsch getippt'; Answer = 'zzzzzzzz' }
        ) {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA', 'RA') -Option @{ Scopes = $script:ScopesWithTermination }
            $orphan = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-template' -Version 1 -CreatedType 'approvedByAdmin'
            $script:Answers.Enqueue($Answer)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].RoleUsed | Should -Be $script:TgaName
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 0
            $results[0].TerminationDeclined | Should -Be 1
            $script:Asked.Count | Should -Be 1
            $activations = @(Get-WorldCall -World $script:World -Kind Member -Method POST -Path '*roleAssignmentScheduleRequests' | ForEach-Object { ($_.Body | ConvertFrom-Json).roleDefinitionId })
            $activations | Should -Be @($script:TgaId)
            $question = @(Find-WorldEvent -World $script:World -Like 'QUESTION')
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member' | Where-Object { $_ -gt $question[0] }).Count | Should -Be 0
            $orphan.status | Should -Be 'active'
            @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRelationships/*').Count | Should -Be 0
        }

        It 'activates the termination role once, after the first correct confirmation, for two confirmed relationships' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Eligible @('RA') -Option @{ Scopes = $script:ScopesWithTermination }
            $first = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-1' -Version 1 -CreatedType 'approvedByAdmin'
            $second = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-2' -Version 1 -CreatedType 'approvedByAdmin'
            $script:Answers.Enqueue($false)
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].TerminationDeclined | Should -Be 1
            $results[0].RoleUsed | Should -Be "$script:TgaName; Beenden: $script:RaName"
            $first.status | Should -Be 'active'
            $second.status | Should -Be 'terminated'
            $question = @(Find-WorldEvent -World $script:World -Like 'QUESTION')
            $question.Count | Should -Be 2
            $activation = @(Find-WorldEvent -World $script:World -Like 'POST Member /roleManagement/directory/roleAssignmentScheduleRequests')
            $activation.Count | Should -Be 1
            $activation[0] | Should -BeGreaterThan $question[1]
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 1
        }

        It 'fails the Member when the expiring termination role was deactivated and its re-activation failed, and terminates nothing' {
            $script:BatchAutoRenew = $true
            $memberOption = @{ Scopes = $script:ScopesWithTermination; DurationRefusal = 'The following policy rules failed: ["ExpirationRule"]' }
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option $memberOption
            $ra = Get-TestRole -Key 'RA'
            $member.Active.Add((New-TestInstance -RoleName $ra.Name -RoleId $ra.Id -Start ([datetime]::UtcNow.AddMinutes(-60)) -End ([datetime]::UtcNow.AddMinutes(4)) -AssignmentType 'Activated'))
            $orphan = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-template' -Version 1 -CreatedType 'approvedByAdmin'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeLike "*Rolle deaktiviert, Neuaktivierung fehlgeschlagen*$($script:RaName)*"
            $results[0].Created | Should -Be 1 -Because 'the request was created and accepted before the BEENDEN phase'
            $results[0].Terminated | Should -Be 0
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 1
            $orphan.status | Should -Be 'active'
            @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRelationships/*').Count | Should -Be 0
            $actions = @(Get-WorldCall -World $script:World -Kind Member -Method POST -Path '*roleAssignmentScheduleRequests' | ForEach-Object { $_.Body | ConvertFrom-Json })
            $actions.action | Should -Be @('selfDeactivate', 'selfActivate')
            $actions.roleDefinitionId | Should -Be @($script:RaId, $script:RaId)
            $question = @(Find-WorldEvent -World $script:World -Like 'QUESTION')
            $question.Count | Should -Be 1
            @(Find-WorldEvent -World $script:World -Like 'POST Member /roleManagement/directory/roleAssignmentScheduleRequests')[0] | Should -BeGreaterThan $question[0]
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' -and $_.Message -like 'member1.example.com: Rolle deaktiviert, Neuaktivierung fehlgeschlagen*Es wird nichts mehr gefragt und nichts beendet (Ergebnis: TerminationSkipped = 1).*' }).Count | Should -Be 1
        }

        It 'puts no token in any log line, question, detail or result on this path (deferred activation, one declined, one terminated)' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA', 'RA') -Option @{ Scopes = $script:ScopesWithTermination }
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-1' -Version 1 -CreatedType 'approvedByAdmin' | Out-Null
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-2' -Version 1 -CreatedType 'approvedByAdmin' | Out-Null
            $script:Answers.Enqueue($false)
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Terminated | Should -Be 1
            $results[0].TerminationDeclined | Should -Be 1
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 2
            $tokenValues = @($script:World.Engine.Tokens.Values | ForEach-Object { $_.Token }) + @($script:World.Engine.Msal.Cache.Values | ForEach-Object { $_.Token })
            $tokenValues = @($tokenValues | Where-Object { $_ } | Select-Object -Unique)
            $tokenValues.Count | Should -BeGreaterThan 1
            $everything = (
                @($script:Logged | ForEach-Object { $_.Message }) +
                @($script:Asked | ForEach-Object { $_.Question; $_.Detail }) +
                @($results | ConvertTo-Json -Depth 6)
            ) -join [Environment]::NewLine

            foreach ($tokenValue in $tokenValues) {
                $everything.Contains([string] $tokenValue) | Should -BeFalse
            }

            $everything | Should -Not -Match 'eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.'
            $everything | Should -Not -Match '(?i)Bearer\s+[A-Za-z0-9]'
        }

        It 'resolves no termination role when nothing is confirmed: a Member with only Relationship Administrator eligible is not asked to activate it' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Eligible @('RA') -Option @{ Scopes = $script:ScopesWithTermination }
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'tpl-b0' -Version 3 | Out-Null

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            @(Get-WorldCall -World $script:World -Kind Member -Method POST).Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
        }

        It 'uses an active Global Administrator for the Member and for terminating: one WARNING for the role and tenant, no activation, nothing fails' {
            # Derselbe Weg wie im Live-Fehler, nur über PIM: Die zweite Rückfall-Warnung derselben Sitzung warf vor der Korrektur.
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('GA') -Option @{ Scopes = $script:ScopesWithTermination }
            $orphan = Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-template' -Version 1 -CreatedType 'approvedByAdmin'
            $script:Answers.Enqueue($true)

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $script:Option

            $results[0].Status | Should -Be 'Ready'
            $results[0].Terminated | Should -Be 1
            $results[0].TerminationFailed | Should -Be 0
            $results[0].TerminationSkipped | Should -Be 0
            $results[0].RoleUsed | Should -Be "$script:GaName; Beenden: $script:GaName"
            $orphan.status | Should -Be 'terminated'
            @($script:Logged | Where-Object { $_.Level -eq 'WARN' -and $_.Message -like "Rückfall auf '$($script:GaName)'*member1.example.com*" }).Count | Should -Be 1
            @($script:Logged | Where-Object { $_.Level -eq 'ERROR' }).Count | Should -Be 0
            @(Get-WorldCall -World $script:World -Kind Member -Method POST -Path '*roleAssignmentScheduleRequests').Count | Should -Be 0
            @(Find-WorldEvent -World $script:World -Like 'SIGNIN2 Member').Count | Should -Be 0
        }
    }

    Context 'limits and input' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'refuses more than 20 Members before resolving anything or starting the engine' {
            $members = 1..21 | ForEach-Object { "member$_.example.com" }

            { Invoke-TestBatch -Member $members } | Should -Throw -ExpectedMessage '*21 Member*höchstens 20*mehrere Läufe*'

            Should -Invoke Resolve-AzureTenantId -Times 0 -Exactly
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
        }

        It 'processes exactly 20 Members' {
            foreach ($number in 1..20) {
                $member = Add-TestTenant -World $script:World -Kind Member -Fqdn "member$number.example.com" -Id (New-TestMemberId $number) -Active @('TGA')
                Add-TestRelationship -Master $script:Master -Member $member
            }

            $results = Invoke-TestBatch -Member @(1..20 | ForEach-Object { "member$_.example.com" })

            $results.Count | Should -Be 20
            @($results | Where-Object { $_.Status -eq 'Ready' }).Count | Should -Be 20
            $script:World.Connects.Count | Should -Be 21
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'refuses an invalid tenant identifier before anything runs' {
            { Invoke-TestBatch -Member @('member1.example.com', 'kein Tenant!') } |
                Should -Throw -ExpectedMessage "*Ungültiger Tenant-Bezeichner 'kein Tenant!'*"

            Should -Invoke Resolve-AzureTenantId -Times 0 -Exactly
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
        }

        It 'passes the role and timeout options on to the activation and the confirmation' {
            Set-TestRoles -Tenant $script:Master -Active @('TGA')
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null
            $options = @{
                RoleActivationDurationMinutes = 90
                RoleActivationJustification   = 'CID-2606'
                RoleActivationTicketNumber    = 'CHG-1'
                RoleActivationTicketSystem    = 'ITSM'
                TimeoutMinutes                = 3
            }
            Mock Confirm-GovernanceInvitation { [pscustomobject]@{ Id = 'i1'; ExpirationUtc = [datetime]::UtcNow.AddDays(1) } }

            $results = Invoke-TestBatch -Member @('member1.example.com') -Option $options

            $results[0].Status | Should -Be 'Invited'
            $posted = (Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests')[0].Body | ConvertFrom-Json
            $posted.justification | Should -Be 'CID-2606'
            $posted.scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
            $posted.ticketInfo.ticketNumber | Should -Be 'CHG-1'
            $posted.ticketInfo.ticketSystem | Should -Be 'ITSM'
            Should -Invoke Confirm-GovernanceInvitation -Times 1 -Exactly -ParameterFilter { $TimeoutSeconds -eq 180 }
        }
    }

    Context 'Invoke-MemberWorkflow' {
        BeforeEach {
            Mock Write-Log $script:LogMock
            $script:Member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            $script:Plan = [pscustomobject]@{
                MemberFqdn       = 'member1.example.com'
                MemberTenantId   = $script:Member.Id
                Mode             = 'onboarding'
                MasterTenantName = $null
                ActiveCount      = 0
                ManagedCount     = 0
                Error            = $null
            }
        }

        It 'checks the Master lifetime before the Member signs in and fails the Member without a sign-in' {
            $masterSession = New-ConnectedSession -Kind Master -Wids @($script:TgaId) -Expires ([datetime]::UtcNow.AddMinutes(5))

            $result = Invoke-MemberWorkflow -Plan $script:Plan -MasterSession $masterSession -Engine $script:World.Engine -TimeoutSeconds 600

            $result.Status | Should -Be 'Failed'
            $result.Message | Should -Match "Restlaufzeit.*Master 'master\.example\.com'.*mindestens 15.*neuen Lauf"
            $script:World.Connects.Count | Should -Be 0
            $script:World.Calls.Count | Should -Be 0
        }

        It 'runs the Member in its own session and leaves no session active afterwards' {
            $masterSession = New-ConnectedSession -Kind Master -Wids @($script:TgaId)
            $script:World.Engine.Tokens[$script:MasterId] = New-WorldToken -Tenant $script:Master

            $result = Use-GovernanceSession -Session $masterSession -ScriptBlock {
                Invoke-MemberWorkflow -Plan $script:Plan -MasterSession $masterSession -Engine $script:World.Engine -TimeoutSeconds 600
            }

            $result.Status | Should -Be 'Invited'
            $script:ActiveSession | Should -BeNullOrEmpty
        }

        It 'returns exactly one result object and never throws' {
            Add-TestFailure -Tenant $script:Member -Pattern '/tenantGovernance/' -Status 500
            $masterSession = New-ConnectedSession -Kind Master -Wids @($script:TgaId)

            $result = @(Invoke-MemberWorkflow -Plan $script:Plan -MasterSession $masterSession -Engine $script:World.Engine -TimeoutSeconds 600)

            $result.Count | Should -Be 1
            $result[0].Status | Should -Be 'Failed'
            $result[0].Message | Should -Match '500.*Injected status 500'
            $result[0].Message | Should -Not -Match 'Governance-Lesezugriff'
        }
    }

    Context 'Invoke-MemberPhase1 outside of its session' {
        BeforeEach {
            Mock Write-Log $script:LogMock
        }

        It 'stops before any sign-in or call when it is not run in the session of the Member' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            $memberSession = New-TestSession -Kind Member
            $masterSession = New-TestSession -Kind Master
            $plan = [pscustomobject]@{ MemberFqdn = 'member1.example.com'; MemberTenantId = $member.Id; Mode = 'onboarding'; Error = $null }

            { Invoke-MemberPhase1 -MemberSession $memberSession -MasterSession $masterSession -Plan $plan -TimeoutSeconds 60 } |
                Should -Throw -ExpectedMessage "*'member.example.com'*Use-GovernanceSession*"

            $script:World.Connects.Count | Should -Be 0
            $script:World.Calls.Count | Should -Be 0
        }
    }

    Context 'script run' {
        BeforeEach {
            $script:RunFolder = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('run-' + [guid]::NewGuid().ToString('N'))
            $null = New-Item -ItemType Directory -Path $script:RunFolder

            foreach ($name in $script:EngineRequiredFiles) {
                $null = New-Item -ItemType File -Path (Join-Path -Path $script:RunFolder -ChildPath $name)
            }

            $script:LogFile = Join-Path -Path $script:RunFolder -ChildPath 'handshake.log'
            Mock Import-Module {}
            $global:LASTEXITCODE = 0
            # Die Darstellung hängt von der Umgebung ab (umgeleitete Ausgabe, echte Konsole): NO_COLOR erzwingt den ASCII-Rückfall.
            $script:PreviousNoColor = $env:NO_COLOR
            $env:NO_COLOR = '1'
        }

        AfterEach {
            if ($null -eq $script:PreviousNoColor) {
                Remove-Item -Path Env:\NO_COLOR -ErrorAction SilentlyContinue
            }
            else {
                $env:NO_COLOR = $script:PreviousNoColor
            }

            Remove-Item -LiteralPath $script:RunFolder -Recurse -Force -ErrorAction SilentlyContinue
        }

        It 'prints the banners in order, one notice before every sign-in, the frame of the snapshot and the summary, and keeps the log file plain' {
            foreach ($template in @(
                    New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 2 -Applications 1
                    New-RawTemplate -Name 'Bnk-Tier1-01' -Id 'tpl-b1' -Version '5' -Roles 1
                )) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $path = New-TestConfiguration -Master 'master.example.com' -Group @{ tenantGroupBank = @('member1.example.com') }
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA')
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'tpl-b0' -Version 2 | Out-Null
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $path
                EngineModulePath    = $script:RunFolder
                LogPath             = $script:LogFile
                Confirm             = $false
            }

            $output = & $script:HandshakePath @parameters *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results[0].Status | Should -Be 'Ready'
            $results[0].PSObject.Properties.Name | Should -Be @(
                'Member', 'Status', 'Mode', 'InvitationId', 'InvitationReused', 'RoleUsed', 'RoleActivated', 'Duration', 'DurationSeconds', 'Message', 'Templates', 'TemplateCount',
                'Created', 'Renewed', 'Current', 'Pending', 'Orphans', 'Empty', 'Terminated', 'TerminationFailed', 'TerminationSkipped', 'TerminationDeclined'
            )
            @($results[0].Created, $results[0].Renewed, $results[0].Current) | Should -Be @(1, 1, 0)

            $console = @(Get-ConsoleLineText -Output $output | ForEach-Object { $_ -split '\r?\n' })
            $dot = [string] [char] 0x00B7
            $banners = @($console | Where-Object { $_ -match '^\s*\+=+ .+ =+$' } | ForEach-Object { ($_.Trim() -replace '^\+=+ ', '') -replace ' =+$', '' })
            $banners | Should -Be @(
                'VORBEREITUNG', "PHASE 1 $dot MASTER", "PHASE 2 $dot TEMPLATES", "MEMBER 1 von 1 $dot member1.example.com (reconciliation)",
                'ABGLEICH', 'REQUESTS', 'ANNAHME', 'PRÜFUNG', 'ZUSAMMENFASSUNG'
            )

            # Der Master hat die Rolle schon aktiv (eine Anmeldung); der Member aktiviert sie und meldet ein zweites Mal an.
            $notices = @($console | Where-Object { $_ -match '^\s*\[\?\]\s+(Zweite )?Anmeldung am (Master|Member) ' })
            $notices.Count | Should -Be 3
            @($notices | Where-Object { $_ -match 'Zweite Anmeldung am Member member1\.example\.com: Das gehaltene Token enthält die Rolle noch nicht' }).Count | Should -Be 1
            @($console | Where-Object { $_ -match '^\s*\[\?\]\s+Anmeldung am Master master\.example\.com: Bitte das Konto des Master-Tenants wählen\. Das Anmeldefenster kann hinter anderen Fenstern liegen\.$' }).Count | Should -Be 1
            @($console | Where-Object { $_ -match ('^\s*\[OK\]\s+Angemeldet \S+ ' + [regex]::Escape($dot) + ' Tenant geprüft ' + [regex]::Escape($dot) + ' \d+ Scopes$') }).Count | Should -Be 2
            @($console | Where-Object { $_ -match '^\s*\[INFO\]\s+Anmeldungen: 3 \(Master 1, Member 2\)$' }).Count | Should -Be 1

            @($console | Where-Object { $_ -match "^\s*\[OK\]\s+Rolle 'Tenant Governance Administrator' ist bereits aktiv\.$" }).Count | Should -Be 1
            @($console | Where-Object { $_ -match "^\s*\[OK\]\s+Rolle 'Tenant Governance Administrator' aktiviert\.$" }).Count | Should -Be 1
            @($console | Where-Object { $_ -match '^\s+Rollenaktivierung: \d{2}:\d{2}–\d{2}:\d{2} Uhr$' }).Count | Should -Be 2
            @($console | Where-Object { $_ -match '^\s+Aktuelles Token gültig für weitere \d+ Minuten\.$' }).Count | Should -Be 2
            @($console | Where-Object { $_ -match ('^\s+\| Template\s+Bnk-Tier0-01 ' + [regex]::Escape($dot) + ' Version 3$') }).Count | Should -Be 1
            @($console | Where-Object { $_ -match ('^\s+\| Rolle\s+Rolle 1 ' + [regex]::Escape($dot) + ' Gruppe GDAP-PIE-1$') }).Count | Should -Be 2
            @($console | Where-Object { $_ -match '^\s+\| Wirkung\s+Die Annahme gewährt dem Master diese Rollen im Member-Tenant member1\.example\.com\.$' }).Count | Should -Be 2
            @($console | Where-Object { $_ -match ('^\s*\[OK\]\s+Template \d von 2 ' + [regex]::Escape($dot) + " member1\.example\.com: Beziehung zum Template '[^']+' ist aktiv \(Version \d") }).Count | Should -Be 2
            @($console | Where-Object { $_ -match '^\s+member1\.example\.com\s+Ready\s+1\s+1\s+0\s+0\s+0\s+0\s+0\s+\d\d:\d\d:\d\d$' }).Count | Should -Be 1

            $log = [System.IO.File]::ReadAllText($script:LogFile)
            $log | Should -Not -Match '[\u001B\u2190-\u21FF\u2500-\u257F\u25A0-\u25FF\u2700-\u27BF]'
            $log | Should -Match '\[INFO\] === VORBEREITUNG ==='
            $log | Should -Match '\[INFO\] --- ABGLEICH ---'
            $log | Should -Match '\[INFO\] === ZUSAMMENFASSUNG ==='
            $log | Should -Match '\[INFO\] Signed in as '
            $log | Should -Match '\[INFO\] Snapshot des Requests req-\S+ für member1\.example\.com'
            $log | Should -Match '\[INFO\] Anmeldungen: 3 \(Master 1, Member 2\)'
        }

        It 'shows the detail lines on the console only with -Diagnostic and writes them to the log file in either case' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                GovernedTenantFqdn  = 'member1.example.com'
                EngineModulePath    = $script:RunFolder
                LogPath             = $script:LogFile
            }

            $quiet = & $script:HandshakePath @parameters *>&1
            $quietConsole = (Get-ConsoleLineText -Output $quiet) -join "`n"
            $quietLog = Get-Content -LiteralPath $script:LogFile -Raw
            Remove-Item -LiteralPath $script:LogFile
            $loud = & $script:HandshakePath @parameters -Diagnostic *>&1
            $loudConsole = (Get-ConsoleLineText -Output $loud) -join "`n"

            $quietConsole | Should -Not -Match 'Signed in as|Governance-Lesezugriff'
            $quietLog | Should -Match 'Signed in as'
            $quietLog | Should -Match "Das Zugriffstoken enthält die Rolle 'Tenant Governance Administrator' \(Claim wids\)\."
            $quietLog | Should -Not -Match "Governance-Lesezugriff in 'member1\.example\.com': HTTP 200\."
            $loudConsole | Should -Match 'Signed in as'
            $loudConsole | Should -Match "Das Zugriffstoken enthält die Rolle 'Tenant Governance Administrator' \(Claim wids\)\."
            $loudConsole | Should -Not -Match "Governance-Lesezugriff in 'member1\.example\.com': HTTP 200\."
            @($loud | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] }).Count | Should -Be 1
        }

        It 'marks a WARN and an ERROR line of the console with the symbol and keeps the level in the log file' {
            $script:Master.SignIn = 'Cancel'
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            $runInformation = $null

            try {
                $null = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -LogPath $script:LogFile -InformationVariable runInformation *>&1
            }
            catch {
                $script:Failure = $_
            }

            $console = @(Get-ConsoleLineText -Output @($runInformation) | ForEach-Object { $_ -split '\r?\n' })
            @($console | Where-Object { $_ -match '^\s*\[WARN\]\s+Sign-in did not complete for master\.example\.com$' }).Count | Should -Be 1
            @($console | Where-Object { $_ -match '^\s*\[FEHLER\]\s+Master master\.example\.com: ' }).Count | Should -Be 1
            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $log | Should -Match '\[WARN\] Sign-in did not complete for master\.example\.com'
            $log | Should -Match '\[ERROR\] Master master\.example\.com:'
        }

        It 'emits one result per Member with all properties, writes the log and leaves the exit code at 0' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -LogPath $script:LogFile *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results.Count | Should -Be 1
            $results[0].Status | Should -Be 'Invited'
            $results[0].PSObject.Properties.Name | Should -Be @(
                'Member', 'Status', 'Mode', 'InvitationId', 'InvitationReused', 'RoleUsed', 'RoleActivated', 'Duration', 'DurationSeconds', 'Message', 'Templates', 'TemplateCount',
                'Created', 'Renewed', 'Current', 'Pending', 'Orphans', 'Empty', 'Terminated', 'TerminationFailed', 'TerminationSkipped', 'TerminationDeclined'
            )
            $LASTEXITCODE | Should -Be 0
            ($output | Out-String) | Should -Match 'Phase 1 abgeschlossen: 1 Invited'
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match 'Phase 1 abgeschlossen: 1 Invited\. Phase 2 \(Request und Annahme\) entfällt ohne -ConfigurationPath\.'
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'sets the exit code to 1 when a Member failed and still emits every result' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') -Option @{ SignIn = 'Cancel' } | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') | Out-Null

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com', 'member2.example.com' -EngineModulePath $script:RunFolder *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results.Status | Should -Be @('Failed', 'Invited')
            $LASTEXITCODE | Should -Be 1
        }

        It 'leaves the exit code at 0 when every Member is only planned under -WhatIf' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -WhatIf *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results.Status | Should -Be @('Planned')
            $LASTEXITCODE | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'ends with an error and signs in to no Member when the Master fails' {
            $script:Master.SignIn = 'Cancel'
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            {
                & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -LogPath $script:LogFile *>&1
            } | Should -Throw -ExpectedMessage '*vor dem ersten Member abgebrochen*'

            $script:World.Connects | Should -Be @($script:MasterId)
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match '\[ERROR\] Master master\.example\.com:'
            Should -Invoke Remove-AzureApiEngine -Times 1 -Exactly
        }

        It 'activates without a duration of its own when the script is called without -RoleActivationDurationMinutes' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            $null = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -LogPath $script:LogFile *>&1

            $posts = @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests')
            $posts.Count | Should -Be 1
            @(($posts[0].Body | ConvertFrom-Json).PSObject.Properties.Name) | Should -Be @('action', 'principalId', 'roleDefinitionId', 'directoryScopeId', 'justification')
            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $log | Should -Match 'Aktivierungsdauer: keine Vorgabe; der Tenant legt sie fest'
            $log | Should -Match 'vom Tenant festgelegte Dauer: 480 Minuten'
            $log | Should -Not -Match 'policies|roleManagementPolic'
        }

        It 'passes -RoleActivationDurationMinutes 90 on as the operator value' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null

            $null = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -RoleActivationDurationMinutes 90 -LogPath $script:LogFile *>&1

            $posts = @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests')
            $posts.Count | Should -Be 1
            ($posts[0].Body | ConvertFrom-Json).scheduleInfo.expiration.duration | Should -Be 'PT1H30M'
            (Get-Content -LiteralPath $script:LogFile -Raw) | Should -Match 'Aktivierungsdauer: 90 Minuten \(Vorgabe des Operators\)'
        }

        It 'reports the refusal of -RoleActivationDurationMinutes 600 by the tenant (ExpirationRule), fails that Member and exits with 1' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ MaximumActivationMinutes = 480 } | Out-Null

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -RoleActivationDurationMinutes 600 *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeLike '*(ExpirationRule): Die angeforderte Dauer von 600 Minuten ist nach der PIM-Richtlinie des Tenants nicht zulässig*Meldung des Tenants*'
            $LASTEXITCODE | Should -Be 1
            @(Get-WorldCall -World $script:World -Method POST -Kind Member -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 1
        }

        It 'stops a Member whose tenant refuses a request without a duration, never guesses a value and exits with 1' {
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') -Option @{ DurationRefusal = 'The following policy rules failed: ["ExpirationRule"]' } | Out-Null

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeLike 'Das Tenant verlangt eine Aktivierungsdauer; -RoleActivationDurationMinutes angeben.*'
            $LASTEXITCODE | Should -Be 1
            @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 1
        }

        It 'renews an expiring PIM activation only when the script is called with -RenewExpiringRole' {
            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1)
            Set-ExpiringRole -Tenant $member -EndMinutes 4

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results[0].Status | Should -Be 'Failed'
            $results[0].Message | Should -BeLike '*Das Skript deaktiviert eine aktive Rolle nur mit -RenewExpiringRole*im Entra Admin Center*deaktivieren und das Skript erneut starten*'
            $LASTEXITCODE | Should -Be 1
            @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests').Count | Should -Be 0

            $global:LASTEXITCODE = 0
            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com' -EngineModulePath $script:RunFolder -RenewExpiringRole *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results[0].Status | Should -Be 'Invited'
            $results[0].RoleActivated | Should -BeTrue
            $LASTEXITCODE | Should -Be 0
            @(Get-WorldCall -World $script:World -Method POST -Path '*/roleAssignmentScheduleRequests' | ForEach-Object { ($_.Body | ConvertFrom-Json).action }) |
                Should -Be @('selfDeactivate', 'selfActivate')
        }

        It 'keeps every token out of the output, the log and the results' {
            $script:LeakedToken = New-SignInToken
            $global:HandshakeTest.LeakedToken = $script:LeakedToken
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Eligible @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') -Option @{ SignIn = 'LeakToken' } | Out-Null

            $output = & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member1.example.com', 'member2.example.com' -EngineModulePath $script:RunFolder -LogPath $script:LogFile *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results.Status | Should -Be @('Invited', 'Failed')

            $issued = @(
                $script:LeakedToken
                $script:World.Engine.Tokens.Values.Token
                $script:World.Engine.Msal.Cache.Values.Token
                $script:World.Engine.Stored.Entry.Token
            ) | Where-Object { $_ } | Select-Object -Unique
            $issued.Count | Should -BeGreaterThan 2

            $everything = ($output | Out-String) + (Get-Content -LiteralPath $script:LogFile -Raw) + ($results | ConvertTo-Json -Depth 10)

            $everything | Should -Not -Match 'eyJ'
            $everything | Should -Match '<redacted'

            foreach ($token in $issued) {
                $everything.Contains($token) | Should -BeFalse
            }
        }

        It 'reports Orphan and Empty as a WARNING on the console and in the log file, never as an error, and terminates nothing' {
            foreach ($template in @(
                    New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 2
                    New-RawTemplate -Name 'Bnk-Tier2-01' -Id 'tpl-b2' -Version '4' -Roles 0
                )) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $member = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA')
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'tpl-b0' -Version 3 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'tpl-b2' -Version 1 | Out-Null
            Add-TestRelationship -Master $script:Master -Member $member -PolicyId 'deleted-template' -Version 1 | Out-Null
            $path = New-TestConfiguration -Master 'master.example.com' -Group @{ tenantGroupBank = @('member1.example.com') }
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $path
                EngineModulePath    = $script:RunFolder
                LogPath             = $script:LogFile
                Confirm             = $false
            }

            $output = & $script:HandshakePath @parameters *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results[0].Status | Should -Be 'Ready'
            @($results[0].Orphans, $results[0].Empty, $results[0].Current) | Should -Be @(1, 1, 1)
            $warnings = @(
                (Get-ConsoleLineText -Output $output) | ForEach-Object { $_ -split '\r?\n' } | Where-Object { $_ -match '^\s*\[WARN\]\s' }
            )
            @($warnings | Where-Object { $_ -match '\[WARN\]\s+member1\.example\.com: Verwaiste Beziehung \S+ \(Orphan\).*deleted-template' }).Count | Should -Be 1
            @($warnings | Where-Object { $_ -match "\[WARN\]\s+member1\.example\.com: Leere Beziehung \S+ \(Empty\).*'Bnk-Tier2-01'" }).Count | Should -Be 1
            # WARN erscheint auf der Konsole als Zeile mit Symbol, nicht mehr im Warnstrom.
            @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 0
            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $log | Should -Match '\[WARN\] member1\.example\.com: Verwaiste Beziehung \S+ \(Orphan\)'
            $log | Should -Match '\[WARN\] member1\.example\.com: Leere Beziehung \S+ \(Empty\)'
            $log | Should -Not -Match '\[ERROR\]'
            # Mit -Confirm:$false beginnt keine Phase BEENDEN; die Schlusszeile nennt nur den Abgleich.
            $log | Should -Match 'Phasen abgeschlossen: Abgleich\. Ergebnis: 1 Ready\.'
            $log | Should -Not -Match '--- BEENDEN ---'
            $log | Should -Not -Match 'Phase 1 und 2 abgeschlossen'
            $LASTEXITCODE | Should -Be 0
            @(Get-WorldCall -World $script:World | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        }

        It 'runs Phase 2 for every Member, asks for nothing with -Confirm:$false and keeps every token out of the output, the log and the results' {
            $script:LeakedToken = New-SignInToken
            $global:HandshakeTest.LeakedToken = $script:LeakedToken

            foreach ($template in @(
                    New-RawTemplate -Name 'Bnk-Tier0-01' -Id 'tpl-b0' -Version '3' -Roles 2 -Applications 1
                    New-RawTemplate -Name 'Bnk-Tier1-01' -Id 'tpl-b1' -Version '5' -Roles 1
                )) {
                $script:Master.PolicyTemplates.Add($template)
            }

            $path = New-TestConfiguration -Master 'master.example.com' -Group @{ tenantGroupBank = @('member1.example.com', 'member2.example.com') }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            $second = Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA')
            Add-TestFailure -Tenant $second -Pattern 'governanceRequests/' -Method PATCH -Status 500 -Message "Serverfehler mit Bearer $($script:LeakedToken)"
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $path
                EngineModulePath    = $script:RunFolder
                LogPath             = $script:LogFile
                Confirm             = $false
            }

            $output = & $script:HandshakePath @parameters *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results.Status | Should -Be @('Ready', 'Failed')
            @($results[0].Created, $results[0].Pending) | Should -Be @(2, 0)
            $results[1].Pending | Should -Be 2
            $LASTEXITCODE | Should -Be 1
            @(Get-WorldCall -World $script:World -Method POST -Path '*/governanceRequests').Count | Should -Be 4
            @(Get-WorldCall -World $script:World -Method PATCH -Path '*/governanceRequests/*').Count | Should -Be 3

            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $console = $output | Out-String
            $issued = @(
                $script:LeakedToken
                $script:World.Engine.Tokens.Values.Token
                $script:World.Engine.Msal.Cache.Values.Token
            ) | Where-Object { $_ } | Select-Object -Unique
            $issued.Count | Should -BeGreaterThan 1
            $everything = $console + $log + ($results | ConvertTo-Json -Depth 10)

            $log | Should -Match 'Snapshot des Requests'
            $log | Should -Match 'Bearer <redacted>'
            # Die Schlusszeile nennt nur die Schritte, die liefen: ohne Kandidaten kein Beenden.
            $log | Should -Match 'Phasen abgeschlossen: Abgleich, Requests, Annahme\. Ergebnis: 1 Failed, 1 Ready\.'
            $everything | Should -Not -Match 'eyJ'

            foreach ($token in $issued) {
                $everything.Contains($token) | Should -BeFalse
            }
        }

        It 'stops a script run with a foreign configuration before the engine module is imported and before any sign-in' {
            $path = New-TestConfiguration -Master 'other.example.com' -Group @{ tenantGroupBank = @('member1.example.com') }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null

            {
                & $script:HandshakePath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $path -EngineModulePath $script:RunFolder *>&1
            } | Should -Throw -ExpectedMessage "*gehört zum Master 'other.example.com', nicht zu 'master.example.com'*"

            Should -Invoke Import-Module -Times 0 -Exactly
            Should -Invoke Resolve-AzureTenantId -Times 0 -Exactly
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
            $script:World.Connects.Count | Should -Be 0
        }

        It 'prints the template plan of every Member to the console and the log and keeps every token out of all of it' {
            $script:LeakedToken = New-SignInToken
            $global:HandshakeTest.LeakedToken = $script:LeakedToken
            foreach ($name in 'Bnk-Tier0-01', 'Bnk-Tier1-02', 'Atr-Tier0-01') {
                $script:Master.PolicyTemplates.Add((New-RawTemplate -Name $name -Version '2' -Roles 2))
            }

            $path = New-TestConfiguration -Master 'master.example.com' -Group @{ tenantGroupBank = @('member1.example.com', 'member2.example.com') }
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member1.example.com' -Id (New-TestMemberId 1) -Active @('TGA') | Out-Null
            Add-TestTenant -World $script:World -Kind Member -Fqdn 'member2.example.com' -Id (New-TestMemberId 2) -Active @('TGA') -Option @{ SignIn = 'LeakToken' } | Out-Null

            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $path
                EngineModulePath    = $script:RunFolder
                LogPath             = $script:LogFile
                Confirm             = $false
            }
            $output = & $script:HandshakePath @parameters *>&1

            $results = @($output | Where-Object { $null -ne $_.PSObject.Properties['InvitationReused'] })
            $results.Status | Should -Be @('Ready', 'Failed')
            $results[0].Templates.DisplayName | Should -Be @('Bnk-Tier0-01', 'Bnk-Tier1-02')
            $results[1].TemplateCount | Should -Be 2

            $log = Get-Content -LiteralPath $script:LogFile -Raw
            $console = $output | Out-String
            $consoleText = (Get-ConsoleLineText -Output $output) -join [Environment]::NewLine
            $dot = [string] [char] 0x00B7
            $row = 'member1\.example\.com\s+tenantGroupBank\s+Bnk\s+Bnk-Tier0-01\s+2\s+0\s+2\s+0'

            # Die Konsole zeigt die kurze Fassung, die Logdatei die Tabelle; die Tabelle steht auf der Konsole nur mit -Diagnostic.
            $consoleText | Should -Match ('Template-Plan member1\.example\.com ' + $dot + ' Gruppe tenantGroupBank ' + $dot + ' Präfix Bnk ' + $dot + ' 2 verwaltet ' + $dot + ' 1 ignoriert \(andere Gruppen\)')
            $consoleText | Should -Match 'Bnk-Tier0-01  v2  2 Zuweisungen'
            $consoleText | Should -Match 'Bnk-Tier1-02  v2  2 Zuweisungen'
            $consoleText | Should -Not -Match $row
            $log | Should -Match '\[INFO\] Template-Plan für member1\.example\.com \(Gruppe tenantGroupBank, Präfix Bnk\)'
            $log | Should -Match ('\[INFO\] ' + $row)
            $log | Should -Match 'Templates im Master für Präfix Bnk: verwaltet: 2, ignoriert \(andere Gruppen\): 1, nicht verwaltet \(Name mit Präfix\): 0, default übersprungen: 0\.'

            $issued = @(
                $script:LeakedToken
                $script:World.Engine.Tokens.Values.Token
                $script:World.Engine.Msal.Cache.Values.Token
            ) | Where-Object { $_ } | Select-Object -Unique
            $issued.Count | Should -BeGreaterThan 1
            $everything = $console + $log + ($results | ConvertTo-Json -Depth 10)

            $everything | Should -Not -Match 'eyJ'

            foreach ($token in $issued) {
                $everything.Contains($token) | Should -BeFalse
            }
        }
    }
}
