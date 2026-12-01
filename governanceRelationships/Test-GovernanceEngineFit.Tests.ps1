#Requires -Modules Pester

Describe 'Governance engine preflight and activation' {
    BeforeAll {
        $fitScriptPath = Join-Path $PSScriptRoot 'Test-GovernanceEngineFit.ps1'
        . $fitScriptPath `
            -GoverningTenantFqdn '00000000-0000-0000-0000-000000000001' `
            -GovernedTenantFqdn '00000000-0000-0000-0000-000000000002'

        if (-not (Get-Command -Name Connect-AzureApiEngine -ErrorAction SilentlyContinue)) {
            function global:Connect-AzureApiEngine {
                param([object] $Engine, [string] $TenantId, [string] $ClientId)
                throw 'test stub'
            }
        }

        function Get-FitTestTenant {
            param(
                [Parameter(Mandatory)][string] $Fqdn,
                [Parameter(Mandatory)][string] $TenantId,
                [Parameter(Mandatory)][ValidateSet('governing', 'governed')][string] $Kind
            )

            return [pscustomobject]@{
                Fqdn                  = $Fqdn
                TenantId              = $TenantId
                Kind                  = $Kind
                SignedInAccount       = ''
                Connected             = $false
                Claims                = $null
                ClaimsReady           = $false
                MfaReady              = $false
                MissingScopes         = @()
                ConsentReady          = $false
                PrincipalId           = $null
                ReadyForParallelProbe = $false
                PimReady              = $false
                ActiveRole            = $null
                EligibleRole          = $null
                PreflightReady        = $false
                ActivationReady       = $false
                ActivationBlockReason = ''
            }
        }

        function Get-FitTestClaim {
            param(
                [Parameter(Mandatory)][string] $TenantId,
                [Parameter(Mandatory)][string] $Upn,
                [Parameter(Mandatory)][string[]] $Scopes,
                [Parameter()][string[]] $Amr = @('mfa'),
                [Parameter()][string[]] $Wids = @()
            )

            return [pscustomobject]@{
                TenantId = $TenantId
                Upn      = $Upn
                AppId    = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
                Scopes   = $Scopes
                Amr      = $Amr
                Acrs     = @('p1')
                Wids     = $Wids
                IssuedAt = [datetime]::UtcNow
                Expires  = [datetime]::UtcNow.AddHours(1)
            }
        }
    }

    BeforeEach {
        $script:CheckResults = [System.Collections.Generic.List[object]]::new()
        $script:InteractiveSignIns = 0
        $script:ActivatedTenants = @{}
        $script:RoleTemplateId = '1981f584-96e9-4a6f-95b0-f522373f8fae'
        $script:GoverningId = '00000000-0000-0000-0000-000000000011'
        $script:MemberId = '00000000-0000-0000-0000-000000000012'
        $script:GoverningFqdn = 'governing.example.com'
        $script:MemberFqdn = 'member.example.com'
        $script:GoverningScopes = @(
            'TenantGovernance-Setting.Read.All'
            'TenantGovernance-Invitation.Read.All'
            'TenantGovernance-Relationship.Read.All'
            'TenantGovernance-Request.ReadWrite.All'
            'TenantGovernance-PolicyTemplate.Read.All'
            'RoleEligibilitySchedule.Read.Directory'
            'RoleAssignmentSchedule.ReadWrite.Directory'
            'User.Read'
        )
        $script:MemberScopes = @(
            'TenantGovernance-Invitation.ReadWrite.All'
            'TenantGovernance-Request.ReadWrite.All'
            'RoleEligibilitySchedule.Read.Directory'
            'RoleAssignmentSchedule.ReadWrite.Directory'
            'User.Read'
        )
    }

    It 'reports one member consent failure and sends no PIM write or /me probe for that member' {
        $tenants = @(
            (Get-FitTestTenant -Fqdn $script:GoverningFqdn -TenantId $script:GoverningId -Kind governing)
            (Get-FitTestTenant -Fqdn $script:MemberFqdn -TenantId $script:MemberId -Kind governed)
        )

        Mock Connect-EngineTenant {
            return [pscustomobject]@{
                EffectiveTenant = $TenantId
                ExpiresAt       = [datetimeoffset]::UtcNow.AddHours(1)
            }
        }
        Mock Get-EngineTokenClaim {
            if ($TenantId -eq $script:GoverningId) {
                return Get-FitTestClaim `
                    -TenantId $script:GoverningId `
                    -Upn 'admin@governing.example.com' `
                    -Scopes $script:GoverningScopes
            }

            return Get-FitTestClaim `
                -TenantId $script:MemberId `
                -Upn 'admin@member.example.com' `
                -Scopes @(
                    'TenantGovernance-Invitation.ReadWrite.All'
                    'TenantGovernance-Request.ReadWrite.All'
                )
        }
        Mock Get-PrincipalId {
            return [guid]::NewGuid().ToString()
        }
        Mock Get-PimRoleInstance {
            if ($Kind -eq 'Active') {
                return $null
            }

            return [pscustomobject]@{
                RoleTemplateId   = $script:RoleTemplateId
                DirectoryScopeId = '/'
                StartUtc         = [datetime]::UtcNow.AddDays(-1)
                EndUtc           = $null
            }
        }
        Mock Test-GovernanceApi {
            return [pscustomobject]@{
                Success    = $false
                StatusCode = 403
                Error      = 'forbidden: Insufficient directory role.'
                RequestId  = 'request-id'
                Items      = @()
            }
        }
        Mock Enable-PimRole
        Mock Wait-PimRoleActive

        Invoke-EngineFit `
            -Engine ([object]::new()) `
            -Tenants $tenants `
            -RoleName 'Tenant Governance Administrator' `
            -Activate

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq $script:MemberFqdn -and
                $_.Check -eq 'consent-scopes' -and
                $_.Status -eq 'fail'
            }
        ).Count | Should -Be 1

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq $script:MemberFqdn -and
                $_.Check -in @('pim-state', 'role-in-token', 'governance-api') -and
                $_.Status -eq 'skipped'
            }
        ).Count | Should -Be 3

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq '(all tenants)' -and
                $_.Check -eq 'parallel-requests' -and
                $_.Status -eq 'skipped'
            }
        ).Count | Should -Be 1

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq '(all tenants)' -and
                $_.Check -eq 'activation-gate' -and
                $_.Status -eq 'skipped'
            }
        ).Count | Should -Be 1

        Should -Invoke Get-PrincipalId -Times 1 -Exactly
        Should -Invoke Get-PimRoleInstance -Times 2 -Exactly
        Should -Invoke Test-GovernanceApi -Times 1 -Exactly
        Should -Invoke Enable-PimRole -Times 0 -Exactly
        Should -Invoke Wait-PimRoleActive -Times 0 -Exactly
    }

    It 'activates only after every tenant passes the global preflight' {
        $tenants = @(
            (Get-FitTestTenant -Fqdn $script:GoverningFqdn -TenantId $script:GoverningId -Kind governing)
            (Get-FitTestTenant -Fqdn $script:MemberFqdn -TenantId $script:MemberId -Kind governed)
        )

        Mock Connect-EngineTenant {
            return [pscustomobject]@{
                EffectiveTenant = $TenantId
                ExpiresAt       = [datetimeoffset]::UtcNow.AddHours(1)
            }
        }
        Mock Get-EngineTokenClaim {
            $wids = if ($script:ActivatedTenants.ContainsKey($TenantId)) {
                @($script:RoleTemplateId)
            }
            else {
                @()
            }
            $scopes = if ($TenantId -eq $script:GoverningId) {
                $script:GoverningScopes
            }
            else {
                $script:MemberScopes
            }

            return Get-FitTestClaim `
                -TenantId $TenantId `
                -Upn ("admin@$TenantId.example.com") `
                -Scopes $scopes `
                -Wids $wids
        }
        Mock Get-PrincipalId {
            return [guid]::NewGuid().ToString()
        }
        Mock Get-PimRoleInstance {
            if ($Kind -eq 'Active') {
                return $null
            }

            return [pscustomobject]@{
                RoleTemplateId   = $script:RoleTemplateId
                DirectoryScopeId = '/'
                StartUtc         = [datetime]::UtcNow.AddDays(-1)
                EndUtc           = $null
            }
        }
        Mock Test-GovernanceApi {
            if ($null -ne $Tenant.ActiveRole) {
                return [pscustomobject]@{
                    Success    = $true
                    StatusCode = 200
                    Error      = ''
                    RequestId  = 'request-id'
                    Items      = @()
                }
            }

            return [pscustomobject]@{
                Success    = $false
                StatusCode = 403
                Error      = 'forbidden: Insufficient directory role.'
                RequestId  = 'request-id'
                Items      = @()
            }
        }
        Mock Enable-PimRole {
            $script:ActivatedTenants[$TenantId] = $true
            return 'Provisioned'
        }
        Mock Wait-PimRoleActive {
            return [pscustomobject]@{
                RoleTemplateId   = $script:RoleTemplateId
                DirectoryScopeId = '/'
                StartUtc         = [datetime]::UtcNow
                EndUtc           = [datetime]::UtcNow.AddMinutes(60)
            }
        }
        Mock Test-ParallelRequest {
            Add-CheckResult -Tenant '(all tenants)' -Check 'parallel-requests' -Status pass `
                -Detail 'mocked parallel probe'
        }

        Invoke-EngineFit `
            -Engine ([object]::new()) `
            -Tenants $tenants `
            -RoleName 'Tenant Governance Administrator' `
            -Activate

        Should -Invoke Enable-PimRole -Times 2 -Exactly
        Should -Invoke Wait-PimRoleActive -Times 2 -Exactly

        @(
            $script:CheckResults | Where-Object {
                $_.Check -eq 'activation-gate' -and $_.Status -eq 'pass'
            }
        ).Count | Should -Be 1

        @(
            $script:CheckResults | Where-Object {
                $_.Check -eq 'activation' -and $_.Status -eq 'pass'
            }
        ).Count | Should -Be 2

        @(
            $script:CheckResults | Where-Object {
                $_.Check -eq 'token-silent' -and $_.Status -eq 'pass'
            }
        ).Count | Should -Be 2

        @(
            $script:CheckResults | Where-Object {
                $_.Check -eq 'governance-api-after' -and $_.Status -eq 'pass'
            }
        ).Count | Should -Be 2
    }

    It 'performs no PIM writes during activation WhatIf' {
        $tenants = @(
            (Get-FitTestTenant -Fqdn $script:GoverningFqdn -TenantId $script:GoverningId -Kind governing)
            (Get-FitTestTenant -Fqdn $script:MemberFqdn -TenantId $script:MemberId -Kind governed)
        )

        Mock Connect-EngineTenant {
            return [pscustomobject]@{
                EffectiveTenant = $TenantId
                ExpiresAt       = [datetimeoffset]::UtcNow.AddHours(1)
            }
        }
        Mock Get-EngineTokenClaim {
            $scopes = if ($TenantId -eq $script:GoverningId) {
                $script:GoverningScopes
            }
            else {
                $script:MemberScopes
            }

            return Get-FitTestClaim `
                -TenantId $TenantId `
                -Upn ("admin@$TenantId.example.com") `
                -Scopes $scopes
        }
        Mock Get-PrincipalId {
            return [guid]::NewGuid().ToString()
        }
        Mock Get-PimRoleInstance {
            if ($Kind -eq 'Active') {
                return $null
            }

            return [pscustomobject]@{
                RoleTemplateId   = $script:RoleTemplateId
                DirectoryScopeId = '/'
                StartUtc         = [datetime]::UtcNow.AddDays(-1)
                EndUtc           = $null
            }
        }
        Mock Test-GovernanceApi {
            return [pscustomobject]@{
                Success    = $false
                StatusCode = 403
                Error      = 'forbidden: Insufficient directory role.'
                RequestId  = 'request-id'
                Items      = @()
            }
        }
        Mock Enable-PimRole
        Mock Wait-PimRoleActive
        Mock Test-ParallelRequest {
            Add-CheckResult -Tenant '(all tenants)' -Check 'parallel-requests' -Status pass `
                -Detail 'mocked parallel probe'
        }

        Invoke-EngineFit `
            -Engine ([object]::new()) `
            -Tenants $tenants `
            -RoleName 'Tenant Governance Administrator' `
            -Activate `
            -WhatIf

        Should -Invoke Enable-PimRole -Times 0 -Exactly
        Should -Invoke Wait-PimRoleActive -Times 0 -Exactly
        Should -Invoke Get-EngineTokenClaim -Times 2 -Exactly

        @(
            $script:CheckResults | Where-Object {
                $_.Check -eq 'activation' -and $_.Status -eq 'skipped'
            }
        ).Count | Should -Be 2
    }

    It 'blocks activation when an eligible token has no MFA claim' {
        $tenants = @(
            (Get-FitTestTenant -Fqdn $script:GoverningFqdn -TenantId $script:GoverningId -Kind governing)
            (Get-FitTestTenant -Fqdn $script:MemberFqdn -TenantId $script:MemberId -Kind governed)
        )

        Mock Connect-EngineTenant {
            return [pscustomobject]@{
                EffectiveTenant = $TenantId
                ExpiresAt       = [datetimeoffset]::UtcNow.AddHours(1)
            }
        }
        Mock Get-EngineTokenClaim {
            $scopes = if ($TenantId -eq $script:GoverningId) {
                $script:GoverningScopes
            }
            else {
                $script:MemberScopes
            }
            $amr = if ($TenantId -eq $script:MemberId) {
                @('pwd')
            }
            else {
                @('mfa')
            }

            return Get-FitTestClaim `
                -TenantId $TenantId `
                -Upn ("admin@$TenantId.example.com") `
                -Scopes $scopes `
                -Amr $amr
        }
        Mock Get-PrincipalId {
            return [guid]::NewGuid().ToString()
        }
        Mock Get-PimRoleInstance {
            if ($Kind -eq 'Active') {
                return $null
            }

            return [pscustomobject]@{
                RoleTemplateId   = $script:RoleTemplateId
                DirectoryScopeId = '/'
                StartUtc         = [datetime]::UtcNow.AddDays(-1)
                EndUtc           = $null
            }
        }
        Mock Test-GovernanceApi {
            return [pscustomobject]@{
                Success    = $false
                StatusCode = 403
                Error      = 'forbidden: Insufficient directory role.'
                RequestId  = 'request-id'
                Items      = @()
            }
        }
        Mock Enable-PimRole
        Mock Wait-PimRoleActive
        Mock Test-ParallelRequest

        Invoke-EngineFit `
            -Engine ([object]::new()) `
            -Tenants $tenants `
            -RoleName 'Tenant Governance Administrator' `
            -Activate

        Should -Invoke Enable-PimRole -Times 0 -Exactly

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq '(all tenants)' -and
                $_.Check -eq 'activation-gate' -and
                $_.Status -eq 'fail'
            }
        ).Count | Should -Be 1

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq $script:MemberFqdn -and
                $_.Check -eq 'activation' -and
                $_.Status -eq 'skipped'
            }
        ).Count | Should -Be 1
    }

    It 'blocks every Graph read when the token tenant is wrong' {
        $tenant = Get-FitTestTenant `
            -Fqdn $script:MemberFqdn `
            -TenantId $script:MemberId `
            -Kind governed

        Mock Connect-EngineTenant {
            return [pscustomobject]@{
                Account         = 'admin@governing.example.com'
                EffectiveTenant = $TenantId
                ExpiresAt       = [datetimeoffset]::UtcNow.AddHours(1)
            }
        }
        Mock Get-EngineTokenClaim {
            return Get-FitTestClaim `
                -TenantId $script:GoverningId `
                -Upn 'admin@governing.example.com' `
                -Scopes $script:MemberScopes
        }
        Mock Get-PrincipalId
        Mock Get-PimRoleInstance
        Mock Test-GovernanceApi

        Test-TenantReadiness `
            -Engine ([object]::new()) `
            -Tenant $tenant `
            -RoleName 'Tenant Governance Administrator'

        $tenant.ActivationReady | Should -BeFalse

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq $script:MemberFqdn -and
                $_.Check -eq 'tenant-check' -and
                $_.Status -eq 'fail'
            }
        ).Count | Should -Be 1

        Should -Invoke Get-PrincipalId -Times 0 -Exactly
        Should -Invoke Get-PimRoleInstance -Times 0 -Exactly
        Should -Invoke Test-GovernanceApi -Times 0 -Exactly
    }

    It 'rejects the same resolved tenant on both sides' {
        if (-not (Get-Command -Name Resolve-AzureTenantId -ErrorAction SilentlyContinue)) {
            function global:Resolve-AzureTenantId {
                param([string] $Tenant, [int] $TimeoutSeconds)
                throw 'test stub'
            }
        }

        Mock Resolve-AzureTenantId {
            return $script:GoverningId
        }

        {
            Resolve-TenantList `
                -Governing $script:GoverningFqdn `
                -Governed $script:MemberFqdn
        } | Should -Throw '*listed more than once*'
    }

    It 'terminates when interactive sign-in returns no token' {
        Mock Connect-AzureApiEngine {
            return $null
        }

        {
            Connect-EngineTenant `
                -Engine ([object]::new()) `
                -TenantId $script:MemberId
        } | Should -Throw "*ended without a token*"
    }

    It 'blocks a renewed sign-in that uses a different account' {
        $tenant = Get-FitTestTenant `
            -Fqdn $script:MemberFqdn `
            -TenantId $script:MemberId `
            -Kind governed
        $tenant.SignedInAccount = 'intended@member.example.com'
        $tenant.Claims = Get-FitTestClaim `
            -TenantId $script:MemberId `
            -Upn $tenant.SignedInAccount `
            -Scopes $script:MemberScopes
        $tenant.ActiveRole = [pscustomobject]@{
            RoleTemplateId   = $script:RoleTemplateId
            DirectoryScopeId = '/'
            StartUtc         = [datetime]::UtcNow.AddMinutes(-5)
            EndUtc           = [datetime]::UtcNow.AddMinutes(55)
        }

        Mock Get-EngineTokenClaim {
            $account = if ($NewSignIn) {
                'other@member.example.com'
            }
            else {
                'intended@member.example.com'
            }
            $wids = if ($NewSignIn) {
                @($script:RoleTemplateId)
            }
            else {
                @()
            }

            return Get-FitTestClaim `
                -TenantId $script:MemberId `
                -Upn $account `
                -Scopes $script:MemberScopes `
                -Wids $wids
        }
        Mock Test-GovernanceApi

        Invoke-TenantActivation `
            -Engine ([object]::new()) `
            -Tenant $tenant `
            -RoleName 'Tenant Governance Administrator'

        @(
            $script:CheckResults | Where-Object {
                $_.Check -eq 'token-fresh' -and
                $_.Status -eq 'fail' -and
                $_.Detail -match 'different|preserve the validated identity'
            }
        ).Count | Should -Be 1
        Should -Invoke Test-GovernanceApi -Times 0 -Exactly
    }

    It 'accepts a complete sign-in in the expected tenant' {
        $tenant = Get-FitTestTenant `
            -Fqdn $script:MemberFqdn `
            -TenantId $script:MemberId `
            -Kind governed

        Mock Connect-EngineTenant {
            return [pscustomobject]@{
                Account         = 'admin@member.example.com'
                EffectiveTenant = $TenantId
                ExpiresAt       = [datetimeoffset]::UtcNow.AddHours(1)
            }
        }
        Mock Get-EngineTokenClaim {
            return Get-FitTestClaim `
                -TenantId $script:MemberId `
                -Upn 'admin@member.example.com' `
                -Scopes $script:MemberScopes `
                -Wids @($script:RoleTemplateId)
        }
        Mock Get-PrincipalId {
            return [guid]::NewGuid().ToString()
        }
        Mock Get-PimRoleInstance {
            if ($Kind -eq 'Active') {
                return [pscustomobject]@{
                    RoleTemplateId   = $script:RoleTemplateId
                    DirectoryScopeId = '/'
                    StartUtc         = [datetime]::UtcNow.AddDays(-1)
                    EndUtc           = [datetime]::UtcNow.AddMinutes(30)
                }
            }

            return $null
        }
        Mock Test-GovernanceApi {
            return [pscustomobject]@{
                Success    = $true
                StatusCode = 200
                Error      = ''
                RequestId  = 'request-id'
                Items      = @()
            }
        }

        Test-TenantReadiness `
            -Engine ([object]::new()) `
            -Tenant $tenant `
            -RoleName 'Tenant Governance Administrator'

        $tenant.SignedInAccount | Should -Be 'admin@member.example.com'
        $tenant.PreflightReady | Should -BeTrue
        $tenant.ActivationReady | Should -BeTrue

        @(
            $script:CheckResults | Where-Object {
                $_.Tenant -eq $script:MemberFqdn -and
                $_.Check -eq 'tenant-check' -and
                $_.Status -eq 'pass'
            }
        ).Count | Should -Be 1
        Should -Invoke Test-GovernanceApi -Times 1 -Exactly
    }
}
