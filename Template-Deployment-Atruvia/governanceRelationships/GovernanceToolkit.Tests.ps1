#Requires -Modules Pester

BeforeAll {
    $script:RelationshipsRoot = $PSScriptRoot
    $script:ToolkitRoot = Join-Path -Path $PSScriptRoot -ChildPath 'GovernanceToolkit'
    $script:LauncherPath = Join-Path -Path $PSScriptRoot -ChildPath 'Start-GovernanceToolkit.ps1'
    $script:EndToEndPath = Join-Path -Path $PSScriptRoot -ChildPath 'Invoke-GovernanceRelationship.ps1'

    . $script:LauncherPath

    $script:MasterId = '00000000-0000-0000-0000-0000000000a1'
    $script:MemberId = '00000000-0000-0000-0000-0000000000b2'
    $script:TgaRoleId = '00000000-0000-0000-0000-0000000000d1'
    $script:RelAdminRoleId = '00000000-0000-0000-0000-0000000000d2'

    $script:EngineStubNames = @(
        'New-AzureApiEngine'
        'Start-AzureApiEngine'
        'Stop-AzureApiEngine'
        'Remove-AzureApiEngine'
        'Connect-AzureApiEngine'
        'Invoke-AzureApiRequest'
        'Resolve-AzureTenantId'
    )

    if (-not ('GovernanceToolkitTests.AzureApiRetryPolicyConfig' -as [type])) {
        $stubTypes = @'
namespace GovernanceToolkitTests {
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
            [GovernanceToolkitTests.AzureApiRetryPolicyConfig] $RetryPolicyConfig,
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

    function New-ToolkitTestJwt {
        param([hashtable] $Claims)

        $encode = {
            param($Value)
            [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Value | ConvertTo-Json -Compress))).TrimEnd('=').Replace('+', '-').Replace('/', '_')
        }

        return '{0}.{1}.{2}' -f (& $encode @{ alg = 'none'; typ = 'JWT' }), (& $encode $Claims), 'dGVzdC1zaWduYXR1cmU'
    }

    function New-FakeHostUi {
        param([string[]] $Answers = @())

        $queue = [System.Collections.Generic.Queue[string]]::new()
        foreach ($answer in $Answers) {
            $queue.Enqueue($answer)
        }

        $ui = [pscustomobject]@{
            Queue     = $queue
            ReadCount = 0
        }
        $ui | Add-Member -MemberType ScriptMethod -Name ReadLine -Value {
            $this.ReadCount++
            if ($this.Queue.Count -gt 0) {
                return $this.Queue.Dequeue()
            }
            return 'Q'
        }
        return $ui
    }

    function New-FakeEngineWithTokens {
        param([hashtable] $TokensByTenant)

        $msal = [pscustomobject]@{ Tokens = $TokensByTenant }
        $msal | Add-Member -MemberType ScriptMethod -Name AcquireInteractiveAsync -Value {
            param($TenantId, $Scopes, $ClientId, $RedirectUri, $LoginHint, $CancellationToken)
            $tokenText = [string] $this.Tokens[$TenantId]
            $entry = [pscustomobject]@{ TenantId = $TenantId; Token = $tokenText }
            $tcs = [System.Threading.Tasks.TaskCompletionSource[object]]::new()
            $tcs.SetResult($entry)
            return $tcs.Task
        }

        $engine = [pscustomobject]@{ Msal = $msal; StoredTokens = @{} }
        $engine | Add-Member -MemberType ScriptMethod -Name SetTokenForTenantAndScope -Value {
            param($TenantId, $Scope, $Entry)
            $this.StoredTokens["$TenantId|$Scope"] = $Entry
        }
        return $engine
    }

    function Get-CapturedConsoleLines {
        param([object[]] $Output)

        $lines = [System.Collections.Generic.List[string]]::new()
        $builder = [System.Text.StringBuilder]::new()
        $open = $false

        foreach ($item in @($Output)) {
            if ($item -isnot [System.Management.Automation.InformationRecord]) {
                continue
            }
            $data = $item.MessageData
            $isHost = $data -is [System.Management.Automation.HostInformationMessage]
            $text = if ($isHost) { [string] $data.Message } else { [string] $data }
            [void] $builder.Append($text)
            $open = $true

            if (-not ($isHost -and $data.NoNewLine)) {
                $lines.Add($builder.ToString())
                [void] $builder.Clear()
                $open = $false
            }
        }

        if ($open) {
            $lines.Add($builder.ToString())
        }

        return $lines.ToArray()
    }
}

AfterAll {
    foreach ($name in $script:EngineStubNames) {
        Remove-Item -Path "function:global:$name" -ErrorAction SilentlyContinue
    }
    Remove-Variable -Name ToolkitTest -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Toolkit file structure, architecture and German documentation' {
    BeforeAll {
        $script:ExpectedRootScripts = @(
            'Start-GovernanceToolkit.ps1'
            'Invoke-GovernanceRelationship.ps1'
            'Get-GovernanceTemplate.ps1'
            'Get-GovernanceRelationship.ps1'
            'Compare-GovernanceRelationship.ps1'
            'New-GovernanceRelationshipRequest.ps1'
            'Approve-GovernanceRelationshipRequest.ps1'
            'Find-GovernanceRelationshipCandidate.ps1'
            'Remove-GovernanceRelationshipCandidate.ps1'
            'Find-GovernanceTenantOnboardingCandidate.ps1'
            'Invoke-GovernanceTenantOnboarding.ps1'
        )
        $script:ExpectedToolkitModules = @(
            'Engine.ps1'
            'Authentication.ps1'
            'Pim.ps1'
            'Templates.ps1'
            'Relationships.ps1'
            'Termination.ps1'
            'Diagnostics.ps1'
            'Console.ps1'
        )
        $script:AllToolkitPaths = @(
            foreach ($name in $script:ExpectedRootScripts) { Join-Path -Path $script:RelationshipsRoot -ChildPath $name }
            foreach ($name in $script:ExpectedToolkitModules) { Join-Path -Path $script:ToolkitRoot -ChildPath $name }
        )
    }

    It 'provides every required operator script and GovernanceToolkit module without parse errors or backticks' {
        $backtick = [string] [char] 96
        $oldCandidateScript = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationship.ps1'

        Test-Path -LiteralPath $oldCandidateScript |
            Should -BeFalse -Because 'the renamed toolkit-only entry point does not need a compatibility wrapper'

        foreach ($filePath in $script:AllToolkitPaths) {
            Test-Path -LiteralPath $filePath -PathType Leaf | Should -BeTrue -Because "$filePath must exist"

            $tokens = $null
            $parseErrors = $null
            $null = [System.Management.Automation.Language.Parser]::ParseFile($filePath, [ref] $tokens, [ref] $parseErrors)
            @($parseErrors).Count | Should -Be 0 -Because "$filePath must parse cleanly"

            $rawText = [System.IO.File]::ReadAllText($filePath)
            ($rawText -split '\r?\n')[0] | Should -BeExactly '#Requires -Version 7.6'
            $rawText | Should -Not -Match ([regex]::Escape($backtick))
            $rawText | Should -Not -Match 'Connect-MgGraph|Disconnect-MgGraph|Get-MgContext|Set-MgGraphOption|Microsoft\.Graph'
        }
    }

    It 'keeps presentation functions exclusively in Console.ps1 and avoids duplicating core functions across operator scripts' {
        foreach ($scriptName in $script:ExpectedRootScripts) {
            $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath $scriptName
            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref] $tokens, [ref] $errors)
            $defined = @(
                $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
                    ForEach-Object { $_.Name }
            )

            if ($scriptName -ne 'Start-GovernanceToolkit.ps1') {
                $defined | Should -BeNullOrEmpty -Because "$scriptName must reuse GovernanceToolkit functions without redefining them"
            }

            $hostCalls = @(
                $ast.FindAll({
                        param($n)
                        $n -is [System.Management.Automation.Language.CommandAst] -and
                        $n.GetCommandName() -in @('Write-Host', 'Write-Warning', 'Write-Output', 'Out-Host')
                    }, $true)
            )
            $hostCalls | Should -BeNullOrEmpty -Because "$scriptName must delegate console presentation to Console.ps1"
        }
    }

    It 'keeps the master-only comparison and request-creation paths free of the 20-Member token-session limit' {
        $comparePath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Compare-GovernanceRelationship.ps1'
        $creationPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'New-GovernanceRelationshipRequest.ps1'
        $relationshipsPath = Join-Path -Path $script:ToolkitRoot -ChildPath 'Relationships.ps1'

        foreach ($filePath in @($comparePath, $creationPath)) {
            [System.IO.File]::ReadAllText($filePath) |
                Should -Not -Match 'Assert-MemberLimit'
        }

        $comparisonCreationText = [System.IO.File]::ReadAllText($relationshipsPath)
        $comparisonCreationText | Should -Match '(?s)function Invoke-GovernanceRelationshipComparison.*SkipMemberLimit'
        $compareText = [System.IO.File]::ReadAllText($comparePath)
        $compareText | Should -Match 'Invoke-GovernanceRelationshipComparison.*-SkipMemberLimit'
        $relationshipsText = [System.IO.File]::ReadAllText($relationshipsPath)
        $relationshipsText | Should -Match 'Invoke-GovernanceRelationshipComparison.*-SkipMemberLimit'
    }

    It 'documents every script and every function in German with SYNOPSIS, DESCRIPTION, PARAMETER, OUTPUTS and NOTES' {
        $missingDocs = [System.Collections.Generic.List[string]]::new()

        foreach ($filePath in $script:AllToolkitPaths) {
            $leaf = Split-Path -Path $filePath -Leaf
            $rawText = [System.IO.File]::ReadAllText($filePath)
            if ($rawText -notmatch '(?s)<#.*?\.SYNOPSIS.*?\.DESCRIPTION.*?#>') {
                $missingDocs.Add("$leaf -> missing script-level German help header")
            }

            $tokens = $null
            $errors = $null
            $ast = [System.Management.Automation.Language.Parser]::ParseFile($filePath, [ref] $tokens, [ref] $errors)
            $functions = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)

            foreach ($fn in $functions) {
                $help = $fn.GetHelpContent()
                if ($null -eq $help) {
                    $missingDocs.Add("$leaf :: $($fn.Name) -> no comment-based help")
                    continue
                }
                foreach ($requiredSection in @('Synopsis', 'Description', 'Notes')) {
                    if ([string]::IsNullOrWhiteSpace($help.$requiredSection)) {
                        $missingDocs.Add("$leaf :: $($fn.Name) -> missing .$($requiredSection.ToUpperInvariant())")
                    }
                }
                if ($help.Outputs.Count -eq 0) {
                    $missingDocs.Add("$leaf :: $($fn.Name) -> missing .OUTPUTS")
                }
                $parameters = @($fn.Body.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
                foreach ($paramName in $parameters) {
                    if (-not $help.Parameters.ContainsKey($paramName.ToUpperInvariant())) {
                        $missingDocs.Add("$leaf :: $($fn.Name) -> missing .PARAMETER $paramName")
                    }
                }
            }
        }

        $missingDocs | Should -BeNullOrEmpty
    }

    It 'preserves all parameters of Invoke-GovernanceRelationship.ps1 for direct CLI invocation' {
        $common = [System.Management.Automation.PSCmdlet]::CommonParameters + [System.Management.Automation.PSCmdlet]::OptionalCommonParameters
        $actual = @((Get-Command -Name $script:EndToEndPath).Parameters.Keys | Where-Object { $_ -notin $common } | Sort-Object)
        $expected = @(
            'ConfigurationPath', 'Diagnostic', 'EngineModulePath', 'GovernedTenantFqdn', 'GoverningTenantFqdn', 'LogPath',
            'RenewExpiringRole', 'RoleActivationDurationMinutes', 'RoleActivationJustification',
            'RoleActivationTicketNumber', 'RoleActivationTicketSystem', 'TimeoutMinutes'
        ) | Sort-Object

        $actual | Should -Be $expected
        (Get-Command -Name $script:EndToEndPath).Parameters.ContainsKey('WhatIf') | Should -BeTrue
    }

    It 'exposes the focused onboarding parameters without changing the legacy end-to-end contract' {
        $candidatePath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'
        $onboardingPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'
        $candidateCommand = Get-Command -Name $candidatePath
        $onboardingCommand = Get-Command -Name $onboardingPath

        $candidateCommand.Parameters.ContainsKey('GoverningTenantFqdn') | Should -BeTrue
        $candidateCommand.Parameters.ContainsKey('ConfigurationPath') | Should -BeTrue
        $candidateCommand.Parameters.ContainsKey('GovernedTenantFqdn') | Should -BeTrue
        foreach ($parameterName in @(
                'GoverningTenantFqdn'
                'ConfigurationPath'
                'GovernedTenantFqdn'
                'EngineModulePath'
                'RoleActivationDurationHours'
                'RenewExpiringRole'
                'RoleActivationTimeoutSeconds'
                'PimJustification'
                'PimTicketNumber'
                'PimTicketSystem'
                'LogPath'
                'Diagnostic'
                'WhatIf'
                'Confirm'
            )) {
            $onboardingCommand.Parameters.ContainsKey($parameterName) |
                Should -BeTrue -Because "$parameterName is part of the focused onboarding contract"
        }
    }

    It 'keeps the onboarding controller free of reconciliation, maintenance and termination calls' {
        $onboardingPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'
        $relationshipsPath = Join-Path -Path $script:ToolkitRoot -ChildPath 'Relationships.ps1'
        $scriptText = [System.IO.File]::ReadAllText($onboardingPath)
        $relationshipsText = [System.IO.File]::ReadAllText($relationshipsPath)
        $tokens = $null
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($relationshipsPath, [ref] $tokens, [ref] $errors)
        $batchFunction = $ast.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Invoke-GovernanceTenantOnboardingBatch'
            }, $true)
        $batchText = $batchFunction.Body.Extent.Text

        foreach ($forbidden in @(
                'Invoke-MemberPhase2'
                'Get-ReconciliationPlan'
                'Invoke-TerminationPhase'
                'Get-TerminationCandidate'
                'Write-ReconciliationReport'
            )) {
            $scriptText | Should -Not -Match [regex]::Escape($forbidden)
            $batchText | Should -Not -Match [regex]::Escape($forbidden)
        }

        $scriptTokens = $null
        $scriptErrors = $null
        $scriptAst = [System.Management.Automation.Language.Parser]::ParseFile($onboardingPath, [ref] $scriptTokens, [ref] $scriptErrors)
        @(
            $scriptAst.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.CommandAst] -and
                    $node.GetCommandName() -eq 'Read-Host'
                }, $true)
        ).Count | Should -Be 0
        $relationshipsText | Should -Match 'function Get-GovernanceOnboardingPlan'
        $relationshipsText | Should -Match 'function Get-OrCreateGovernanceInvitation'
        $relationshipsText | Should -Match 'function New-GovernanceInitialRequest'
        $relationshipsText | Should -Match 'function Invoke-GovernanceInitialRequestAcceptance'
        $relationshipsText | Should -Match 'function Test-GovernanceOnboardingResult'
    }

    It 'creates onboarding result objects without maintenance-only fields' {
        $started = [DateTime]::UtcNow
        $result = New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -MemberTenantId $script:MemberId -Status 'Onboarded' -StartedAt $started -CompletedAt $started
        $candidate = New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -MemberTenantId $script:MemberId -Status 'NotOnboarded'

        @($candidate.PSObject.Properties.Name) | Should -Be @(
            'MemberName', 'MemberTenantFqdn', 'MemberTenantId', 'Status', 'ActiveRelationshipCount',
            'PendingInitialRequestCount', 'InvitationId', 'InvitationStatus', 'Reason', 'Error', 'Diagnostics'
        )
        @($result.PSObject.Properties.Name) | Should -Be @(
            'MemberName', 'MemberTenantFqdn', 'MemberTenantId', 'Status', 'InvitationId', 'InvitationCreated',
            'InvitationReused', 'TemplatesRequired', 'InitialRequestsFound', 'InitialRequestsCreated',
            'RequestsAccepted', 'RequestsSkipped', 'RequestsFailed', 'RelationshipsExpected',
            'RelationshipsVerified', 'AuthenticationIdentity', 'StartedAt', 'CompletedAt', 'Duration',
            'Error', 'Diagnostics'
        )
        foreach ($maintenanceField in @('Stale', 'Renewed', 'Orphans', 'Terminated', 'TerminationSkipped')) {
            $result.PSObject.Properties[$maintenanceField] | Should -BeNullOrEmpty
        }
    }

    It 'exposes startup hours instead of minutes on Start-GovernanceToolkit.ps1' {
        $launcherCommand = Get-Command -Name $script:LauncherPath

        $launcherCommand.Parameters.ContainsKey('GoverningTenantFqdn') | Should -BeTrue
        $launcherCommand.Parameters.ContainsKey('ConfigurationPath') | Should -BeTrue
        $launcherCommand.Parameters.ContainsKey('RoleActivationDurationHours') | Should -BeTrue
        $launcherCommand.Parameters.ContainsKey('RoleActivationDurationMinutes') | Should -BeFalse
    }
}

Describe 'Operator menu display and routing' {
    BeforeEach {
        $script:CommonOpts = @{
            EngineModulePath            = 'C:\EngineStub'
            RoleActivationJustification = 'Toolkit-Test'
            RoleActivationTicketNumber  = 'INC-42'
            RoleActivationTicketSystem  = 'Jira'
            RenewExpiringRole           = $true
            TimeoutMinutes              = 15
            LogPath                     = ''
            Diagnostic                  = $false
        }
        $script:FakeMasterSession = [pscustomobject]@{
            Account            = 'admin@master.example.com'
            Kind               = 'Master'
            TenantFqdn         = 'master.example.com'
            TenantId           = $script:MasterId
            RoleName           = 'Tenant Governance Administrator'
            RoleDefinitionId   = $script:TgaRoleId
            RoleStartUtc       = [DateTime]::UtcNow.AddMinutes(-5)
            RoleEndUtc         = [DateTime]::UtcNow.AddHours(1).AddMinutes(55)
            RoleAssignmentType = 'Activated'
            RoleAssignments    = @()
            RoleReady          = $true
            SignInCount        = 1
        }
        $script:FakeStartupContext = [pscustomobject]@{
            GoverningTenantFqdn          = 'master.example.com'
            ConfigurationPath            = 'C:\Config\governanceRelationships.json'
            Engine                       = [pscustomobject]@{ Name = 'engine' }
            EngineModulePath             = 'C:\EngineStub'
            MasterSession                = $script:FakeMasterSession
            MasterAccount                = $script:FakeMasterSession.Account
            MasterSignInCount            = 1
            ConfiguredMembers            = @('member1.example.com', 'member2.example.com', 'member3.example.com')
            RoleActivationDurationHours  = 2
            RoleActivationDurationMinutes = 120
            ActiveRoles                  = @()
            GovernanceRoleIds            = @{}
        }
    }

    AfterEach {
        Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue
    }

    It 'uses unique German request confirmation keys and [S] to stop' {
        $script:ConfirmationLines = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log {
            $script:ConfirmationLines.Add([string] $Message)
        }
        Reset-GovernanceRequestAcceptanceConfirmation
        $ui = New-FakeHostUi -Answers @('?', 'S')

        $decision = Read-GovernanceRequestAcceptanceDecision -Target 'member.example.com / Template T / Request r1' -HostUi $ui

        $decision | Should -BeExactly 'Stop'
        @($script:ConfirmationLines | Where-Object { $_ -eq '[A] Ja, alle' }).Count | Should -Be 2
        @($script:ConfirmationLines | Where-Object { $_ -eq '[J] Ja' }).Count | Should -Be 2
        @($script:ConfirmationLines | Where-Object { $_ -eq '[N] Nein' }).Count | Should -Be 2
        @($script:ConfirmationLines | Where-Object { $_ -eq '[K] Nein, keine' }).Count | Should -Be 2
        @($script:ConfirmationLines | Where-Object { $_ -eq '[S] Anhalten' }).Count | Should -Be 2
        @($script:ConfirmationLines | Where-Object { $_ -eq '[?] Hilfe' }).Count | Should -Be 2
        $script:ConfirmationLines | Should -Contain (
            'J nimmt nur diesen Request an; A alle folgenden; N lehnt nur diesen ab; K alle folgenden ab; ' +
            'S stoppt die weitere Annahme. Es wird ausschließlich ein bestätigter Request-PATCH gesendet.'
        )
        $ui.ReadCount | Should -Be 2
    }

    It 'preserves Yes-to-all and No-to-all for only the current request batch' {
        Reset-GovernanceRequestAcceptanceConfirmation
        $yesUi = New-FakeHostUi -Answers @('A')
        (Read-GovernanceRequestAcceptanceDecision -Target 'r1' -HostUi $yesUi) | Should -BeExactly 'Proceed'
        (Read-GovernanceRequestAcceptanceDecision -Target 'r2' -HostUi $yesUi) | Should -BeExactly 'Proceed'
        $yesUi.ReadCount | Should -Be 1

        Reset-GovernanceRequestAcceptanceConfirmation
        $noUi = New-FakeHostUi -Answers @('K')
        (Read-GovernanceRequestAcceptanceDecision -Target 'r1' -HostUi $noUi) | Should -BeExactly 'Decline'
        (Read-GovernanceRequestAcceptanceDecision -Target 'r2' -HostUi $noUi) | Should -BeExactly 'Decline'
        $noUi.ReadCount | Should -Be 1
    }

    It 'renders only the German operator menu for the implemented 1-11 handlers' {
        $captured = Show-GovernanceToolkitMenu *>&1
        $lines = @(Get-CapturedConsoleLines -Output $captured)
        $joined = $lines -join "`n"
        $plainLines = @($lines | ForEach-Object { $_.Trim() })

        $plainLines | Should -Contain 'ONBOARDING'
        $plainLines | Should -Contain 'ERMITTLUNG UND VERGLEICH'
        $plainLines | Should -Contain 'ANFRAGEN UND ABGLEICH'
        $plainLines | Should -Contain 'BEREINIGUNG'
        $plainLines | Should -Contain 'VOLLSTÄNDIGER ABLAUF'
        $plainLines | Should -Contain '[1] Invoke-GovernanceTenantOnboarding'
        $plainLines | Should -Contain 'Noch nicht verwaltete Member-Tenants über den 3-Wege-Handshake onboarden'
        $plainLines | Should -Contain '[2] Get-GovernanceTemplate'
        $plainLines | Should -Contain 'Vorhandene Governance Policy Templates anzeigen'
        $plainLines | Should -Contain '[3] Get-GovernanceRelationship'
        $plainLines | Should -Contain 'Alle Governance-Beziehungen anzeigen'
        $plainLines | Should -Contain '[4] Get-GovernanceRelationshipForMember'
        $plainLines | Should -Contain 'Governance-Beziehungen für einen bestimmten Member-FQDN anzeigen'
        $plainLines | Should -Contain '[5] Compare-GovernanceRelationship'
        $plainLines | Should -Contain 'Templates mit vorhandenen Governance-Beziehungen vergleichen'
        $plainLines | Should -Contain '[6] New-GovernanceRelationshipRequest'
        $plainLines | Should -Contain 'Anfragen für fehlende oder veraltete Beziehungen erstellen'
        $plainLines | Should -Contain '[7] Approve-GovernanceRelationshipRequest'
        $plainLines | Should -Contain 'Ausstehende Anfragen annehmen und das Ergebnis überprüfen'
        $plainLines | Should -Contain '[8] Find-GovernanceRelationshipCandidate'
        $plainLines | Should -Contain 'Verwaiste oder leere Governance-Beziehungen finden'
        $plainLines | Should -Contain '[9] Remove-GovernanceRelationshipCandidate'
        $plainLines | Should -Contain 'Verwaiste oder leere Governance-Beziehungen nach Bestätigung beenden'
        $joined | Should -Not -Match '\[9\] Remove-GovernanceRelationship(?:\s|$)'
        $joined | Should -Not -Match 'Eine ausgewählte Governance-Beziehung nach Bestätigung beenden'
        $plainLines | Should -Contain '[10] Invoke-GovernanceRelationshipForMember'
        $plainLines | Should -Contain 'Einen konfigurierten Member vollständig abgleichen'
        $plainLines | Should -Contain '[11] Invoke-GovernanceRelationship'
        $plainLines | Should -Contain 'Alle konfigurierten Member vollständig abgleichen'
        $plainLines | Should -Contain '[Q] Toolkit beenden'
        $plainLines | Should -Not -Contain 'GOVERNANCE RELATIONSHIP TOOLKIT'
        $plainLines | Should -Not -Contain 'DISCOVERY'
        $plainLines | Should -Not -Contain 'RECONCILIATION'
        $plainLines | Should -Not -Contain 'END-TO-END'
        $plainLines | Should -Not -Contain 'DIAGNOSE'
        $joined | Should -Not -Match 'AzureApiEngine'
        $joined | Should -Not -Match '\[12\]|\[13\]'

        $displayedNumbers = @(
            [regex]::Matches($joined, '(?m)^\s*\[(?<Number>\d+)\]') |
                ForEach-Object { $_.Groups['Number'].Value }
        )
        $tokens = $null
        $parseErrors = $null
        $launcherAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $script:LauncherPath,
            [ref] $tokens,
            [ref] $parseErrors
        )
        @($parseErrors).Count | Should -Be 0
        $selectionFunction = $launcherAst.Find({
                param($node)
                $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $node.Name -eq 'Invoke-GovernanceToolkitSelection'
            }, $true)
        $handlerNumbers = @(
            [regex]::Matches($selectionFunction.Body.Extent.Text, "(?m)^\s*'(?<Number>\d+)'\s*\{") |
                ForEach-Object { $_.Groups['Number'].Value }
        )

        $displayedNumbers | Should -Be $handlerNumbers
        $displayedNumbers | Should -Be @('1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11')
    }

    It 'renders exactly one German title across the authenticated header and menu' {
        $captured = & {
            Write-GovernanceToolkitHeader -SessionContext $script:FakeStartupContext -PowerShellVersion '7.6.10'
            Show-GovernanceToolkitMenu
        } *>&1
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($lines | Where-Object { $_ -match 'TOOLKIT FÜR GOVERNANCE-BEZIEHUNGEN' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq 'GOVERNANCE RELATIONSHIP TOOLKIT' }).Count | Should -Be 0
    }

    It 'shows the completion block until lowercase or uppercase H and then renders the main-menu separator' -ForEach @(
        'H'
        'h'
    ) {
        $ui = New-FakeHostUi -Answers @($_)

        $captured = @(Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen anzeigen' -ResultCount 4 -ResultLabel 'Angezeigte Ergebnisse' -HostUi $ui *>&1)
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($lines | Where-Object { $_ -like '| *AUSGABE ABGESCHLOSSEN*|' }).Count | Should -Be 1
        ($lines -join [Environment]::NewLine) | Should -Match 'Vorgang:.*Governance-Beziehungen anzeigen'
        ($lines -join [Environment]::NewLine) | Should -Match 'Angezeigte Ergebnisse:.*4'
        $lines | Should -Contain '[H] Zurück zum Hauptmenü'
        $lines | Should -Not -Contain '[Q] Toolkit beenden'
        @($lines | Where-Object { $_ -eq ('=' * 73) }).Count | Should -Be 2
        $lines | Should -Contain ' HAUPTMENÜ'
        $ui.ReadCount | Should -Be 1
    }

    It 'repeats the completion prompt for empty and invalid input without throwing' {
        $ui = New-FakeHostUi -Answers @('', 'x', 'H')

        $captured = @(Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -ResultCount 0 -ResultLabel 'Angezeigte Templates' -HostUi $ui *>&1)
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($lines | Where-Object { $_ -like '*Bitte [[]H] eingeben, um zum Hauptmenü zurückzukehren.*' }).Count | Should -Be 2
        @($lines | Where-Object { $_ -like '*Auswahl eingeben:*' }).Count | Should -Be 3
        ($lines -join [Environment]::NewLine) | Should -Match 'Angezeigte Templates:.*0'
        $ui.ReadCount | Should -Be 3
    }

    It 'separates Member, candidate and termination counts for option 9 completion' {
        $output = @(
            [pscustomobject]@{
                Member     = 'member1.example.com'
                Status     = 'Ready'
                Terminated = 1
                Failed     = @([pscustomobject]@{ Id = 'rel-failed' })
                Skipped    = 1
                Declined   = 1
                Message    = 'Kandidaten verarbeitet.'
            }
            [pscustomobject]@{
                Member     = 'member2.example.com'
                Status     = 'Ready'
                Terminated = 0
                Failed     = @()
                Skipped    = 0
                Declined   = 0
                Message    = 'Keine verwaisten (Orphan) oder leeren (Empty) Beziehungen zum Beenden vorhanden.'
            }
        )

        $summary = @(Get-GovernanceCandidateTerminationCompletionSummary -Output $output)
        $counts = @{}

        foreach ($entry in $summary) {
            $counts[[string] $entry.Label] = [int] $entry.Count
        }

        $counts['Verarbeitete Member'] | Should -Be 2
        $counts['Gefundene Kandidaten'] | Should -Be 4
        $counts['Beendete Beziehungen'] | Should -Be 1
        $counts['Übersprungene Kandidaten'] | Should -Be 1
        $counts['Abgelehnte Kandidaten'] | Should -Be 1
        $counts['Fehlgeschlagene Beendigungen'] | Should -Be 1
    }

    It 'shows zero candidates and zero terminations for a successful option 9 no-change result' {
        $output = @([pscustomobject]@{
                Member     = 'member1.example.com'
                Status     = 'Ready'
                Terminated = 0
                Failed     = @()
                Skipped    = 0
                Declined   = 0
                Message    = 'Keine verwaisten (Orphan) oder leeren (Empty) Beziehungen zum Beenden vorhanden.'
            })
        $summary = @(Get-GovernanceCandidateTerminationCompletionSummary -Output $output)
        $ui = New-FakeHostUi -Answers @('H')
        $completionParameters = @{
            OperationName = 'Verwaiste oder leere Governance-Beziehungen beenden'
            Summary       = $summary
            HostUi        = $ui
        }
        $captured = @(Show-GovernanceOperationCompletion @completionParameters *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        ($lines -join [Environment]::NewLine) | Should -Match 'Vorgang:.*Verwaiste oder leere Governance-Beziehungen beenden'
        ($lines -join [Environment]::NewLine) | Should -Match 'Verarbeitete Member:.*1'
        ($lines -join [Environment]::NewLine) | Should -Match 'Gefundene Kandidaten:.*0'
        ($lines -join [Environment]::NewLine) | Should -Match 'Beendete Beziehungen:.*0'
        ($lines -join [Environment]::NewLine) | Should -Not -Match 'Verarbeitete Ergebnisse:'
    }

    It 'provides explicit completion presentation metadata for every existing operation <_>' -ForEach @(
        '1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11'
    ) {
        $identity = Get-GovernanceToolkitOperationIdentity -Selection $_

        [string]::IsNullOrWhiteSpace([string] $identity.DisplayName) | Should -BeFalse
        [string]::IsNullOrWhiteSpace([string] $identity.ResultLabel) | Should -BeFalse
    }

    It 'supplies the requested completion labels for templates, relationships and comparison' {
        (Get-GovernanceToolkitOperationIdentity -Selection '2').DisplayName |
            Should -BeExactly 'Governance Policy Templates anzeigen'
        (Get-GovernanceToolkitOperationIdentity -Selection '2').ResultLabel |
            Should -BeExactly 'Angezeigte Templates'
        (Get-GovernanceToolkitOperationIdentity -Selection '3').DisplayName |
            Should -BeExactly 'Governance-Beziehungen anzeigen'
        (Get-GovernanceToolkitOperationIdentity -Selection '1').DisplayName |
            Should -BeExactly 'Member-Tenants onboarden'
        (Get-GovernanceToolkitOperationIdentity -Selection '1').ResultLabel |
            Should -BeExactly 'Ausgewählte Member'
        (Get-GovernanceToolkitOperationIdentity -Selection '5').DisplayName |
            Should -BeExactly 'Templates und Beziehungen abgleichen'
        (Get-GovernanceToolkitOperationIdentity -Selection '5').ResultLabel |
            Should -BeExactly 'Verarbeitete Member'
        (Get-GovernanceToolkitOperationIdentity -Selection '9').DisplayName |
            Should -BeExactly 'Verwaiste oder leere Governance-Beziehungen beenden'
        (Get-GovernanceToolkitOperationIdentity -Selection '9').ResultLabel |
            Should -BeExactly 'Verarbeitete Member'
    }

    It 'aggregates comparison classifications, unique actionable Members and failures without treating OtherGroup as work' {
        $results = @(
            [pscustomobject]@{
                Member          = 'member1.example.com'
                MemberTenantId  = 'id-1'
                Reconciliation  = [pscustomobject]@{
                    Current        = @(1, 2)
                    Missing        = @(1)
                    Stale          = @(1)
                    PendingRequest = @(1)
                    Orphan         = @(1)
                    Empty          = @(1)
                    OtherGroup     = @(1, 2, 3)
                }
                Error           = ''
            }
            [pscustomobject]@{
                Member          = 'member2.example.com'
                MemberTenantId  = 'id-2'
                Reconciliation  = [pscustomobject]@{
                    Current        = @(1, 2, 3)
                    Missing        = @()
                    Stale          = @()
                    PendingRequest = @()
                    Orphan         = @()
                    Empty          = @()
                    OtherGroup     = @(1)
                }
                Error           = ''
            }
            [pscustomobject]@{
                Member          = 'member3.example.com'
                MemberTenantId  = 'id-3'
                Reconciliation  = $null
                Error           = 'Tenant konnte nicht gelesen werden.'
            }
            [pscustomobject]@{
                Member          = 'member4.example.com'
                MemberTenantId  = 'id-4'
                Reconciliation  = [pscustomobject]@{
                    Current        = @()
                    Missing        = @()
                    Stale          = @()
                    PendingRequest = @()
                    Orphan         = @()
                    Empty          = @()
                    OtherGroup     = @(1)
                }
                Error           = ''
            }
        )

        $overview = Get-GovernanceComparisonOverview -Result $results

        $overview.ProcessedMembers | Should -Be 4
        $overview.SuccessfulMembers | Should -Be 3
        $overview.FailedMembers | Should -Be 1
        $overview.ActionableMembers | Should -Be 1
        $overview.NoActionMembers | Should -Be 2
        @($overview.Current, $overview.Missing, $overview.Stale, $overview.PendingRequest, $overview.Orphan, $overview.Empty, $overview.OtherGroup) |
            Should -Be @(5, 1, 1, 1, 1, 1, 5)
        @($overview.FailedMember | ForEach-Object { $_.Member }) |
            Should -Be @('member3.example.com')
    }

    It 'aggregates 801 comparison results with a single linear pass' {
        $results = @(
            1..801 | ForEach-Object {
                [pscustomobject]@{
                    Member = "member$_.example.com"
                    MemberTenantId = "tenant-$_"
                    Reconciliation = [pscustomobject]@{
                        Current=@(1)
                        Missing=@()
                        Stale=@()
                        PendingRequest=@()
                        Orphan=@()
                        Empty=@()
                        OtherGroup=@()
                    }
                    Error = ''
                }
            }
        )

        $overview = Get-GovernanceComparisonOverview -Result $results

        $overview.ProcessedMembers | Should -Be 801
        $overview.SuccessfulMembers | Should -Be 801
        $overview.Current | Should -Be 801
        $overview.ActionableMembers | Should -Be 0
    }

    It 'renders comparison recommendations only for actionable classifications and names all failures' {
        $results = @(
            [pscustomobject]@{
                Member = 'member1.example.com'
                MemberTenantId = 'id-1'
                Reconciliation = [pscustomobject]@{
                    Current=@(1)
                    Missing=@(1)
                    Stale=@(1)
                    PendingRequest=@(1)
                    Orphan=@(1)
                    Empty=@()
                    OtherGroup=@()
                }
                Error = ''
            }
            [pscustomobject]@{ Member = 'member2.example.com'; MemberTenantId = 'id-2'; Reconciliation = $null; Error = 'Fehler zwei' }
            [pscustomobject]@{ Member = 'member3.example.com'; MemberTenantId = 'id-3'; Reconciliation = $null; Error = 'Fehler drei' }
        )

        $captured = @(Write-GovernanceComparisonSummary -Result $results *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join [Environment]::NewLine

        $joined | Should -Match 'Option \[6\] verwenden, um 2 Governance-Requests anzulegen\.'
        $joined | Should -Match '1 ausstehende Governance-Requests'
        $joined | Should -Match 'Option \[7\]'
        $joined | Should -Match '1 verwaiste oder leere Beziehungen'
        $joined | Should -Match 'Option \[9\]'
        $joined | Should -Match 'member2\.example\.com \| Fehler zwei'
        $joined | Should -Match 'member3\.example\.com \| Fehler drei'
    }

    It 'renders a no-action comparison message when only Current and OtherGroup remain' {
        $result = @([pscustomobject]@{
                Member = 'member1.example.com'
                MemberTenantId = 'id-1'
                Reconciliation = [pscustomobject]@{
                    Current=@(1)
                    Missing=@()
                    Stale=@()
                    PendingRequest=@()
                    Orphan=@()
                    Empty=@()
                    OtherGroup=@(1)
                }
                Error = ''
            })

        $captured = @(Write-GovernanceComparisonSummary -Result $result *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join [Environment]::NewLine

        $joined | Should -Match 'Es ist keine Aktion erforderlich\.'
        $joined | Should -Not -Match 'Option \[6\]|Option \[7\]|Option \[9\]'
    }

    It 'aggregates request creation using explicit pending, created and failed fields' {
        $results = @(
            [pscustomobject]@{
                Member='member1.example.com'; Status='Ready'; Missing=1; Stale=1; ExistingPending=1
                RequestsRequired=2; RequestsCreated=2; RequestsFailed=0; RequestsStillPending=3
                ProcessingFailed=$false; Sent=@(); Message=''
            }
            [pscustomobject]@{
                Member='member2.example.com'; Status='Failed'; Missing=1; Stale=0; ExistingPending=0
                RequestsRequired=1; RequestsCreated=0; RequestsFailed=1; RequestsStillPending=0
                ProcessingFailed=$true; Sent=@(); Message='Erstellung fehlgeschlagen'
            }
            [pscustomobject]@{
                Member='member3.example.com'; Status='Ready'; Missing=0; Stale=0; ExistingPending=2
                RequestsRequired=0; RequestsCreated=0; RequestsFailed=0; RequestsStillPending=2
                ProcessingFailed=$false; Sent=@(); Message=''
            }
        )

        $overview = Get-GovernanceRequestCreationOverview -Result $results

        $overview.ProcessedMembers | Should -Be 3
        $overview.SuccessfulMembers | Should -Be 2
        $overview.FailedMembers | Should -Be 1
        @($overview.Missing, $overview.Stale, $overview.ExistingPending, $overview.RequestsRequired, $overview.RequestsCreated, $overview.RequestsFailed, $overview.RequestsStillPending) |
            Should -Be @(2, 1, 3, 3, 2, 1, 5)

        $captured = @(Write-GovernanceRequestCreationSummary -Result $results *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join [Environment]::NewLine
        $joined | Should -Match '(?s)5 ausstehende Governance-Requests.*Option \[7\]'
        $joined | Should -Match 'member3\.example\.com \| Keine Request-Erstellung erforderlich'
    }

    It 'aggregates request acceptance, skips, failures, verification and remaining backlog explicitly' {
        $results = @(
            [pscustomobject]@{
                Member='member1.example.com'; Status='Ready'; RequestsFound=2; RequestsAccepted=2
                RequestsSkipped=0; RequestAcceptanceFailed=0; RelationshipsVerified=2
                RelationshipVerificationFailed=0; RequestsStillPending=0; ProcessingFailed=$false; Message=''
            }
            [pscustomobject]@{
                Member='member2.example.com'; Status='Failed'; RequestsFound=3; RequestsAccepted=1
                RequestsSkipped=1; RequestAcceptanceFailed=1; RelationshipsVerified=0
                RelationshipVerificationFailed=1; RequestsStillPending=2; ProcessingFailed=$true; Message='Fehler'
            }
        )

        $overview = Get-GovernanceRequestAcceptanceOverview -Result $results

        $overview.ProcessedMembers | Should -Be 2
        $overview.SuccessfulMembers | Should -Be 1
        $overview.FailedMembers | Should -Be 1
        @(
            $overview.RequestsFound
            $overview.RequestsAccepted
            $overview.RequestsSkipped
            $overview.RequestAcceptanceFailed
            $overview.RelationshipsVerified
            $overview.RelationshipVerificationFailed
            $overview.RequestsStillPending
        ) | Should -Be @(5, 3, 1, 1, 2, 1, 2)

        $captured = @(Write-GovernanceRequestAcceptanceSummary -Result $results *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join [Environment]::NewLine
        $joined | Should -Match 'Weiterhin ausstehend:\s+2'
        $joined | Should -Match 'member2\.example\.com \| Gefunden 3 \| Angenommen 1 \| Übersprungen 1'
    }

    It 'keeps a partial acceptance backlog of 30 accepted and 70 still pending explicit' {
        $result = @([pscustomobject]@{
                Member                         = 'member1.example.com'
                Status                         = 'Ready'
                RequestsFound                  = 100
                RequestsAccepted               = 30
                RequestsSkipped                = 70
                RequestAcceptanceFailed        = 0
                RelationshipsVerified          = 30
                RelationshipVerificationFailed = 0
                RequestsStillPending           = 70
                ProcessingFailed               = $false
                Message                        = ''
            })

        $overview = Get-GovernanceRequestAcceptanceOverview -Result $result

        $overview.RequestsFound | Should -Be 100
        $overview.RequestsAccepted | Should -Be 30
        $overview.RequestsSkipped | Should -Be 70
        $overview.RelationshipsVerified | Should -Be 30
        $overview.RequestsStillPending | Should -Be 70
        $overview.SuccessfulMembers | Should -Be 1
    }

    It 'reports zero acceptance work for a Member without pending requests' {
        $result = @([pscustomobject]@{
                Member                         = 'member1.example.com'
                Status                         = 'Ready'
                RequestsFound                  = 0
                RequestsAccepted               = 0
                RequestsSkipped                = 0
                RequestAcceptanceFailed        = 0
                RelationshipsVerified          = 0
                RelationshipVerificationFailed = 0
                RequestsStillPending           = 0
                ProcessingFailed               = $false
                Message                        = 'Keine offenen Governance Requests vorhanden.'
            })

        $overview = Get-GovernanceRequestAcceptanceOverview -Result $result

        @(
            $overview.RequestsFound
            $overview.RequestsAccepted
            $overview.RequestsSkipped
            $overview.RequestAcceptanceFailed
            $overview.RelationshipsVerified
            $overview.RelationshipVerificationFailed
            $overview.RequestsStillPending
        ) | Should -Be @(0, 0, 0, 0, 0, 0, 0)
    }

    It 'rejects selections outside the displayed 1-11 range: <_>' -ForEach @('0', '12', '13') {
        Mock Invoke-GovernanceToolkitScript {}

        $outcome = Invoke-GovernanceToolkitSelection -Selection $_ -MasterFqdn 'master.example.com' -CommonOptions $script:CommonOpts

        $outcome.Handled | Should -BeFalse
        $outcome.Quit | Should -BeFalse
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'defaults an empty relationship filter to Active and displays the German filter menu' {
        $ui = New-FakeHostUi -Answers @('')

        $captured = @(Read-GovernanceRelationshipFilter -HostUi $ui *>&1)
        $filter = @($captured | Where-Object { $_ -is [string] })[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        $filter | Should -BeExactly 'Active'
        $ui.ReadCount | Should -Be 1
        $lines | Should -Contain '[1] Nur aktive Beziehungen'
        $lines | Should -Contain '[2] Nur beendete Beziehungen'
        $lines | Should -Contain '[3] Alle Beziehungen'
        ($lines -join [Environment]::NewLine) | Should -Not -Match 'Aktive und ausstehende Beziehungen'
        ($lines -join [Environment]::NewLine) | Should -Not -Match '\[4\]'
    }

    It 'maps relationship filter option <Option> to <Expected>' -ForEach @(
        @{ Option = '1'; Expected = 'Active' }
        @{ Option = '2'; Expected = 'Terminated' }
        @{ Option = '3'; Expected = 'All' }
    ) {
        $ui = New-FakeHostUi -Answers @($Option)

        $filter = Read-GovernanceRelationshipFilter -HostUi $ui

        $filter | Should -BeExactly $Expected
    }

    It 'retries an invalid relationship filter until a supported option is entered' {
        $ui = New-FakeHostUi -Answers @('5', '3')

        $captured = @(Read-GovernanceRelationshipFilter -HostUi $ui *>&1)
        $filter = @($captured | Where-Object { $_ -is [string] })[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        $filter | Should -BeExactly 'All'
        @($lines | Where-Object { $_ -like '*Bitte einen gültigen Filter auswählen.*' }).Count | Should -Be 1
        $ui.ReadCount | Should -Be 2
    }

    It 'treats Q as invalid inside the relationship filter so only the main menu exits the toolkit' {
        $ui = New-FakeHostUi -Answers @('Q', '3')

        $filter = Read-GovernanceRelationshipFilter -HostUi $ui

        $filter | Should -BeExactly 'All'
        $ui.ReadCount | Should -Be 2
    }

    It 'returns from relationship filtering with H without invoking the relationship script' {
        Mock Invoke-GovernanceToolkitScript {}
        $ui = New-FakeHostUi -Answers @('H')

        $selectionParameters = @{
            Selection     = '3'
            MasterFqdn    = 'master.example.com'
            CommonOptions = $script:CommonOpts
            HostUi        = $ui
        }
        $outcome = Invoke-GovernanceToolkitSelection @selectionParameters

        $outcome.Handled | Should -BeTrue
        $outcome.Quit | Should -BeFalse
        @($outcome.Output).Count | Should -Be 0
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        $ui.ReadCount | Should -Be 1
    }

    It 'does not show an operation completion block when H leaves the relationship submenu before retrieval' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceOperationCompletion {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitScript {}
        $ui = New-FakeHostUi -Answers @('3', 'H', 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }

        $captured = @(Start-GovernanceToolkitSession @parameters *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
        $lines | Should -Contain 'HAUPTMENÜ'
    }

    It 'validates the option 4 Member before asking for the relationship filter' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        Mock Invoke-GovernanceToolkitScript {}
        $ui = New-FakeHostUi -Answers @('unknown.example.com', '1')

        {
            $selectionParameters = @{
                Selection     = '4'
                MasterFqdn    = 'master.example.com'
                CommonOptions = $script:CommonOpts
                HostUi        = $ui
            }
            Invoke-GovernanceToolkitSelection @selectionParameters
        } | Should -Throw -ExpectedMessage '*steht nicht in der geladenen Konfiguration*'

        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        $ui.ReadCount | Should -Be 1
    }

    It 'classifies <_> operation output without assuming a Status property' -ForEach @(
        'Governance Policy Template'
        'relationship'
        'structured successful Member result'
        'structured failed Member result'
        'structured failed onboarding result'
        'mixed business and Member output'
        'null output'
        'empty output'
    ) {
        $shape = $_
        $template = [pscustomobject]@{ Id = 'tpl-1'; DisplayName = 'Bnk-Tier0-01'; Version = 1 }
        $relationship = [pscustomobject]@{ Id = 'rel-1'; PolicyId = 'tpl-1'; State = 'Active' }
        $successResult = [pscustomobject]@{ Member = 'member-ready.example.com'; Status = 'Ready'; Message = 'Ready' }
        $failedResult = [pscustomobject]@{ Member = 'member-failed.example.com'; Status = 'Failed'; Message = 'Failed' }
        $failedOnboardingResult = [pscustomobject]@{ MemberTenantFqdn = 'member-onboarding-failed.example.com'; Status = 'Failed'; Error = 'Failed' }
        $operationOutput = switch ($shape) {
            'Governance Policy Template' { @($template) }
            'relationship' { @($relationship) }
            'structured successful Member result' { @($successResult) }
            'structured failed Member result' { @($failedResult) }
            'structured failed onboarding result' { @($failedOnboardingResult) }
            'mixed business and Member output' { @($template, $relationship, $successResult, $failedResult) }
            'null output' { $null }
            'empty output' { @() }
        }

        $failed = @(
            Get-GovernanceFailedMemberResult -Output $operationOutput
        )

        if ($shape -in @('structured failed Member result', 'structured failed onboarding result', 'mixed business and Member output')) {
            $failed.Count | Should -Be 1
            if ($shape -eq 'structured failed onboarding result') {
                $failed[0].MemberTenantFqdn | Should -BeExactly 'member-onboarding-failed.example.com'
            }
            else {
                $failed[0].Member | Should -BeExactly 'member-failed.example.com'
            }
        }
        else {
            $failed.Count | Should -Be 0
        }

        $template.PSObject.Properties['Status'] | Should -BeNullOrEmpty
        $relationship.PSObject.Properties['Status'] | Should -BeNullOrEmpty
    }

    It 'renders multiple templates with all available role and application assignment details' {
        $firstTemplate = [pscustomobject]@{
            Id               = 'tpl-first'
            DisplayName      = 'Bnk-Tier0-01'
            Version          = 2
            Tier             = 0
            Part             = 1
            RoleCount        = 2
            ApplicationCount = 1
            delegatedAdministrationRoleAssignments = @(
                [pscustomobject]@{
                    assignmentId    = 'assignment-1'
                    assignmentType  = 'Eligible'
                    scope           = '/'
                    isEnabled       = $true
                    groupDisplayName = 'GDAP-Bank-Global'
                    group           = [pscustomobject]@{ id = 'group-1'; displayName = 'GDAP-Bank-Global' }
                    roleTemplates   = @(
                        [pscustomobject]@{ id = 'role-1'; name = 'Global Administrator' }
                    )
                }
                [pscustomobject]@{
                    group = [pscustomobject]@{ id = 'group-2' }
                    roleTemplates = @(
                        [pscustomobject]@{ id = 'role-2' }
                    )
                }
            )
            multiTenantApplicationsToProvision = @(
                [pscustomobject]@{
                    assignmentId = 'app-assignment-1'
                    displayName  = 'Governance Application'
                    appId        = 'app-id-1'
                    objectId     = 'service-principal-1'
                    scope        = 'Tenant'
                    requiredResourceAccesses = @(
                        [pscustomobject]@{
                            resourceAppId = 'resource-app-1'
                            permissions = @(
                                [pscustomobject]@{ id = 'permission-1'; name = 'User.Read'; type = 'scope' }
                            )
                        }
                    )
                }
            )
        }
        $emptyTemplate = [pscustomobject]@{
            Id               = 'tpl-empty'
            DisplayName      = 'Bnk-Tier1-01'
            Version          = 3
            Tier             = 1
            Part             = 1
            RoleCount        = 0
            ApplicationCount = 0
            delegatedAdministrationRoleAssignments = @()
            multiTenantApplicationsToProvision = @()
        }

        $listParameters = @{
            GoverningTenantFqdn = 'master.example.com'
            Template            = @($firstTemplate, $emptyTemplate)
        }
        $captured = Write-GovernanceTemplateList @listParameters *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $joined = $lines -join [Environment]::NewLine

        $lines | Should -Contain 'Bnk-Tier0-01'
        $lines | Should -Contain 'Bnk-Tier1-01'
        $lines | Should -Contain 'Template-ID: tpl-first'
        $lines | Should -Contain 'Version: 2'
        $lines | Should -Contain 'Rollenzuweisungen: 2'
        $lines | Should -Contain 'Anwendungszuweisungen: 1'
        $lines | Should -Contain 'Rollenzuweisungen (2):'
        $lines | Should -Contain '[1] Global Administrator'
        $lines | Should -Contain 'Rollen-ID: role-1'
        $lines | Should -Contain 'Gruppenname: GDAP-Bank-Global'
        $lines | Should -Contain 'Gruppen-ID: group-1'
        $lines | Should -Contain 'Zuweisungs-ID: assignment-1'
        $lines | Should -Contain 'Zuweisungstyp: Eligible'
        $lines | Should -Contain 'Bereich: /'
        $lines | Should -Contain 'Status: Ja'
        $lines | Should -Contain '[2] role-2'
        $lines | Should -Contain 'Anwendungszuweisungen (1):'
        $lines | Should -Contain '[1] Governance Application'
        $lines | Should -Contain 'Anwendungs-ID (appId): app-id-1'
        $lines | Should -Contain 'Service-Principal-Objekt-ID: service-principal-1'
        $lines | Should -Contain 'Ressourcen-App-ID: resource-app-1'
        $lines | Should -Contain 'Berechtigung: User.Read (ID: permission-1, Typ: scope)'
        $lines | Should -Contain 'Rollenzuweisungen (0):'
        $lines | Should -Contain 'Anwendungszuweisungen (0):'
        @($lines | Where-Object { $_ -eq 'Keine Rollenzuweisungen vorhanden.' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq 'Keine Anwendungszuweisungen vorhanden.' }).Count | Should -Be 1
        $joined | Should -Not -Match 'Nicht verfügbar.*role-2'
    }

    It 'renders filtered relationship summaries and missing historical templates without changing the objects' {
        $active = [pscustomobject]@{
            id                = 'rel-active'
            status            = 'active'
            governedTenantId  = $script:MemberId
            governedTenantName = 'Member002'
            creationDateTime  = '2026-11-27T11:24:00Z'
            policySnapshot    = [pscustomobject]@{ policyId = 'tpl-1'; version = '2' }
        }
        $terminated = [pscustomobject]@{
            id                = 'rel-terminated'
            status            = 'terminated'
            governedTenantId  = '00000000-0000-0000-0000-0000000000d4'
            governedTenantName = 'Member003'
            createdDateTime   = '2026-10-01T08:00:00Z'
            policySnapshot    = [pscustomobject]@{ policyId = 'tpl-deleted'; version = '1' }
        }
        $originalActive = $active | ConvertTo-Json -Depth 10 -Compress

        $captured = Write-GovernanceRelationshipList -GoverningTenantFqdn 'master.example.com' -RelationshipStatus 'All' -TemplateDisplayName @{ 'tpl-1' = 'Bnk-Tier0-01' } -Relationship @($active, $terminated) *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $memberCaptured = Write-GovernanceRelationshipList -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -GovernedTenantId $script:MemberId -RelationshipStatus 'Active' -TemplateDisplayName @{ 'tpl-1' = 'Bnk-Tier0-01' } -Relationship @($active) *>&1
        $memberLines = @((Get-CapturedConsoleLines -Output $memberCaptured) | ForEach-Object { $_.Trim() })
        $emptyCaptured = Write-GovernanceRelationshipList -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -GovernedTenantId $script:MemberId -RelationshipStatus 'Terminated' -Relationship @() *>&1
        $emptyLines = @((Get-CapturedConsoleLines -Output $emptyCaptured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'BEZIEHUNGEN'
        $lines | Should -Contain 'Member-Filter:       Alle konfigurierten Member'
        $lines | Should -Contain 'Statusfilter:        Alle'
        $lines | Should -Contain 'Gefundene Beziehungen: 2'
        $lines | Should -Contain '[1] Bnk-Tier0-01'
        $lines | Should -Contain 'Template-ID:   tpl-1'
        $lines | Should -Contain 'Member:        Member002'
        $lines | Should -Contain '[2] Nicht mehr vorhanden'
        $lines | Should -Contain 'Template:      Nicht mehr vorhanden'
        $lines | Should -Contain 'Template-ID:   tpl-deleted'
        $memberLines | Should -Contain 'Member-Filter:       Member002'
        $memberLines | Should -Contain 'Member-FQDN:         member.example.com'
        $memberLines | Should -Contain "Member-Tenant-ID:    $($script:MemberId)"
        $memberLines | Should -Contain 'Statusfilter:        Aktiv'
        $memberLines | Should -Contain 'Gefundene Beziehungen: 1'
        $emptyLines | Should -Contain 'Member-FQDN:         member.example.com'
        $emptyLines | Should -Contain "Member-Tenant-ID:    $($script:MemberId)"
        $emptyLines | Should -Contain 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
        ($active | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $originalActive
    }

    It 'does not re-emit option 2 templates as raw objects after their formatted menu display' {
        $script:MenuTemplates = @(
            [pscustomobject]@{ Id = 'tpl-1'; DisplayName = 'Bnk-Tier0-01'; Version = 1 }
            [pscustomobject]@{ Id = 'tpl-2'; DisplayName = 'Bnk-Tier1-01'; Version = 2 }
        )
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Invoke-GovernanceToolkitSelection {
            if ($Selection -eq 'Q') {
                return [pscustomobject]@{ Quit = $true; Handled = $true; Output = @() }
            }

            return [pscustomobject]@{
                Quit    = $false
                Handled = $true
                Output  = $script:MenuTemplates
            }
        }

        $ui = New-FakeHostUi -Answers @('2', 'H', 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }
        $captured = @(Start-GovernanceToolkitSession @parameters *>&1)
        $returnedTemplates = @(
            $captured | Where-Object {
                $null -ne $_.PSObject.Properties['DisplayName'] -and
                $_.DisplayName -like 'Bnk-*'
            }
        )
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $menuPositions = @(
            for ($index = 0; $index -lt $lines.Count; $index++) {
                if ($lines[$index] -eq '[1] Invoke-GovernanceTenantOnboarding') {
                    $index
                }
            }
        )
        $completionPosition = @(
            for ($index = 0; $index -lt $lines.Count; $index++) {
                if ($lines[$index] -like '*AUSGABE ABGESCHLOSSEN*') {
                    $index
                    break
                }
            }
        )[0]
        $separatorPosition = @(
            for ($index = 0; $index -lt $lines.Count; $index++) {
                if ($lines[$index] -eq 'HAUPTMENÜ') {
                    $index
                    break
                }
            }
        )[0]

        $returnedTemplates.Count | Should -Be 0
        $completionPosition | Should -Not -BeNullOrEmpty
        $separatorPosition | Should -Not -BeNullOrEmpty
        $lines | Should -Contain 'HAUPTMENÜ'
        $menuPositions.Count | Should -Be 2
        $menuPositions[0] | Should -BeLessThan $completionPosition
        $separatorPosition | Should -BeLessThan $menuPositions[1]
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 2 -Exactly
        Should -Invoke Write-GovernanceToolkitHeader -Times 1 -Exactly
    }

    It 'does not re-emit raw business objects for interactive menu option <_>' -ForEach @('3', '4', '5', '6', '7') {
        $choice = $_
        $script:MenuRelationships = @(
            [pscustomobject]@{
                id               = 'rel-display-only'
                status           = 'active'
                governedTenantId = $script:MemberId
                policySnapshot   = [pscustomobject]@{ policyId = 'tpl-1'; version = 2 }
            }
        )
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitSelection {
            if ($Selection -eq 'Q') {
                return [pscustomobject]@{ Quit = $true; Handled = $true; Output = @() }
            }

            return [pscustomobject]@{
                Quit    = $false
                Handled = $true
                Output  = $script:MenuRelationships
            }
        }

        $ui = New-FakeHostUi -Answers @($choice, 'H', 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }
        $captured = @(Start-GovernanceToolkitSession @parameters *>&1)
        $returnedRelationships = @(
            $captured | Where-Object {
                $null -ne $_.PSObject.Properties['id'] -and
                [string] $_.id -eq 'rel-display-only'
            }
        )

        $returnedRelationships.Count | Should -Be 0
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
    }

    It 'renders the <Choice> summary before the shared completion block' -ForEach @(
        @{ Choice = '5'; SummaryFunction = 'Write-GovernanceComparisonSummary' }
        @{ Choice = '6'; SummaryFunction = 'Write-GovernanceRequestCreationSummary' }
        @{ Choice = '7'; SummaryFunction = 'Write-GovernanceRequestAcceptanceSummary' }
    ) {
        $script:CompletionSequence = [System.Collections.Generic.List[string]]::new()
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitScript {
            return [pscustomobject]@{
                Member         = 'member1.example.com'
                Status         = 'Ready'
                Reconciliation = [pscustomobject]@{ Current=@(); Missing=@(); Stale=@(); PendingRequest=@(); Orphan=@(); Empty=@(); OtherGroup=@() }
                Missing        = 0
                Stale          = 0
                ExistingPending = 0
                RequestsRequired = 0
                RequestsCreated = 0
                RequestsFailed = 0
                RequestsStillPending = 0
                RequestsFound = 0
                RequestsAccepted = 0
                RequestsSkipped = 0
                RequestAcceptanceFailed = 0
                RelationshipsVerified = 0
                RelationshipVerificationFailed = 0
                ProcessingFailed = $false
                Terminated = 0
                Failed = @()
                Skipped = 0
                Declined = 0
                Message = ''
            }
        }
        Mock Write-GovernanceComparisonSummary { $script:CompletionSequence.Add('summary') }
        Mock Write-GovernanceRequestCreationSummary { $script:CompletionSequence.Add('summary') }
        Mock Write-GovernanceRequestAcceptanceSummary { $script:CompletionSequence.Add('summary') }
        Mock Show-GovernanceOperationCompletion { $script:CompletionSequence.Add('completion') }
        $ui = New-FakeHostUi -Answers @($Choice, 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            MemberFqdn                 = @('member1.example.com')
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }

        $null = Start-GovernanceToolkitSession @parameters *>&1

        $script:CompletionSequence.ToArray() | Should -Be @('summary', 'completion')
        Should -Invoke $SummaryFunction -Times 1 -Exactly
    }

    It 'quits immediately on [Q] without invoking any operator script or engine cmdlet' {
        Mock Invoke-GovernanceToolkitScript {}
        Mock New-AzureApiEngine {}
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceOperationCompletion {}

        $ui = New-FakeHostUi -Answers @('q')
        $sessionParams = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }
        $captured = Start-GovernanceToolkitSession @sessionParams *>&1
        $consoleLines = @(Get-CapturedConsoleLines -Output $captured)

        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke New-AzureApiEngine -Times 0 -Exactly
        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Write-GovernanceToolkitHeader -Times 1 -Exactly
        Should -Invoke Stop-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
        @($consoleLines | Where-Object { $_ -like '*Auswahl eingeben (1-11 oder Q):*' }).Count | Should -Be 1
        ($consoleLines -join "`n") | Should -Not -Match 'Auswahl eingeben \(1-13 oder Q\)'
    }

    It 'retries <_> main-menu input without restarting authentication' -ForEach @(
        'leere'
        'ungültige'
    ) {
        $invalidChoice = if ($_ -eq 'leere') { '' } else { 'x' }
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitScript {}
        $ui = New-FakeHostUi -Answers @($invalidChoice, 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }

        $captured = @(Start-GovernanceToolkitSession @parameters *>&1)
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($lines | Where-Object { $_ -like '*Auswahl eingeben (1-11 oder Q):*' }).Count | Should -Be 2
        @($lines | Where-Object { $_ -like '*Bitte eine gültige Menüoption eingeben.*' }).Count | Should -Be 1
        $ui.ReadCount | Should -Be 2
        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'routes each menu option [1] through [11] to the expected script and forwards parameters without extra prompts when provided: <Choice>' -ForEach @(
        @{ Choice = '1'; ExpectedScript = 'Invoke-GovernanceTenantOnboarding.ps1'; StateChange = $true }
        @{ Choice = '2'; ExpectedScript = 'Get-GovernanceTemplate.ps1'; StateChange = $false }
        @{ Choice = '3'; ExpectedScript = 'Get-GovernanceRelationship.ps1'; StateChange = $false }
        @{ Choice = '4'; ExpectedScript = 'Get-GovernanceRelationship.ps1'; StateChange = $false }
        @{ Choice = '5'; ExpectedScript = 'Compare-GovernanceRelationship.ps1'; StateChange = $false }
        @{ Choice = '6'; ExpectedScript = 'New-GovernanceRelationshipRequest.ps1'; StateChange = $true }
        @{ Choice = '7'; ExpectedScript = 'Approve-GovernanceRelationshipRequest.ps1'; StateChange = $true }
        @{ Choice = '8'; ExpectedScript = 'Find-GovernanceRelationshipCandidate.ps1'; StateChange = $false }
        @{ Choice = '9'; ExpectedScript = 'Remove-GovernanceRelationshipCandidate.ps1'; StateChange = $true }
        @{ Choice = '10'; ExpectedScript = 'Invoke-GovernanceRelationship.ps1'; StateChange = $true }
        @{ Choice = '11'; ExpectedScript = 'Invoke-GovernanceRelationship.ps1'; StateChange = $true }
    ) {
        $script:CapturedCall = $null
        Mock Invoke-GovernanceToolkitScript {
            $script:CapturedCall = [pscustomobject]@{
                ScriptName          = $ScriptName
                Parameters          = $Parameters
                SupportsStateChange = [bool] $SupportsStateChange
            }
            return [pscustomobject]@{ Routed = $Choice }
        }

        $ui = New-FakeHostUi -Answers @()
        $opts = $script:CommonOpts.Clone()
        $opts['RoleActivationDurationMinutes'] = 90

        $selectionParams = @{
            Selection            = $Choice
            MasterFqdn           = 'master.example.com'
            MemberFqdn           = @('member1.example.com')
            ConfigPath           = 'C:\Config\governanceRelationships.json'
            TemplatePrefix       = 'Bnk'
            TargetRelationshipId = @('rel-12345678')
            RelationshipStatus   = 'All'
            CommonOptions        = $opts
            HostUi               = $ui
        }
        $outcome = Invoke-GovernanceToolkitSelection @selectionParams

        $outcome.Handled | Should -BeTrue
        $outcome.Quit | Should -BeFalse
        $ui.ReadCount | Should -Be 0 -Because 'no interactive prompt should happen when CLI parameters are already supplied'
        $script:CapturedCall.ScriptName | Should -BeExactly $ExpectedScript
        $script:CapturedCall.SupportsStateChange | Should -Be $StateChange
        $script:CapturedCall.Parameters['GoverningTenantFqdn'] | Should -BeExactly 'master.example.com'
        $script:CapturedCall.Parameters['RoleActivationDurationMinutes'] | Should -Be 90
        $script:CapturedCall.Parameters['RenewExpiringRole'] | Should -BeTrue
        $script:CapturedCall.Parameters['RoleActivationTicketNumber'] | Should -BeExactly 'INC-42'

        if ($Choice -eq '3') {
            $script:CapturedCall.Parameters.ContainsKey('GovernedTenantFqdn') | Should -BeFalse
            $script:CapturedCall.Parameters['RelationshipStatus'] | Should -BeExactly 'All'
        }
        if ($Choice -eq '4') {
            $script:CapturedCall.Parameters['GovernedTenantFqdn'] | Should -BeExactly 'member1.example.com'
            $script:CapturedCall.Parameters['PromptForMember'] | Should -BeTrue
            $script:CapturedCall.Parameters['RelationshipStatus'] | Should -BeExactly 'All'
            $script:CapturedCall.Parameters['ConfigurationPath'] | Should -BeExactly 'C:\Config\governanceRelationships.json'
        }
        if ($Choice -eq '9') {
            $script:CapturedCall.Parameters['RelationshipId'] | Should -Be @('rel-12345678')
        }
        if ($Choice -eq '11') {
            $script:CapturedCall.Parameters.ContainsKey('GovernedTenantFqdn') | Should -BeFalse
            $script:CapturedCall.Parameters['ConfigurationPath'] | Should -BeExactly 'C:\Config\governanceRelationships.json'
        }
    }

    It 'connects the completion block to every successful interactive operation <_>' -ForEach @(
        '1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11'
    ) {
        $choice = $_
        $identity = Get-GovernanceToolkitOperationIdentity -Selection $choice
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Show-GovernanceOperationCompletion {}
        Mock Invoke-GovernanceToolkitSelection {
            if ($Selection -eq 'Q') {
                return [pscustomobject]@{ Quit = $true; Handled = $true; Completed = $false; Output = @() }
            }

            return [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $true
                Output    = if ($choice -eq '8') { @() } else { @([pscustomobject]@{ Marker = 'structured-result' }) }
            }
        }
        $expectedCount = if ($choice -eq '8') { 0 } else { 1 }
        $ui = New-FakeHostUi -Answers @($choice, 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }

        $captured = @(Start-GovernanceToolkitSession @parameters *>&1)
        $rawOutput = @(
            $captured | Where-Object {
                $null -ne $_.PSObject.Properties['Marker'] -and
                $_.Marker -eq 'structured-result'
            }
        )

        $rawOutput.Count | Should -Be 0
        Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
            $OperationName -ceq $identity.DisplayName -and
            $ResultLabel -ceq $identity.ResultLabel -and
            [int] $ResultCount -eq $expectedCount
        }

        if ($choice -eq '9') {
            Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
                @($Summary | Where-Object { $_.Label -eq 'Verarbeitete Member' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Beendete Beziehungen' }).Count -eq 1
            }
        }
        elseif ($choice -eq '1') {
            Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
                @($Summary | Where-Object { $_.Label -eq 'Ausgewählte Member' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Neu onboardet' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Fehlgeschlagen' }).Count -eq 1
            }
        }
        elseif ($choice -eq '5') {
            Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
                @($Summary | Where-Object { $_.Label -eq 'Verarbeitete Member' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Member mit Handlungsbedarf' }).Count -eq 1
            }
        }
        elseif ($choice -eq '6') {
            Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
                @($Summary | Where-Object { $_.Label -eq 'Requests erstellt' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Requests fehlgeschlagen' }).Count -eq 1
            }
        }
        elseif ($choice -eq '7') {
            Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
                @($Summary | Where-Object { $_.Label -eq 'Requests angenommen' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Erfolgreich verifiziert' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Weiterhin ausstehend' }).Count -eq 1
            }
        }
    }

    It 'processes option <_> with one scalar FQDN per configured Member in sequence' -ForEach @('5', '6', '7', '8') {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $script:SequentialBindings = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $script:SequentialBindings.Add([pscustomobject]@{
                    ScriptName = $ScriptName
                    Member     = $Parameters.GovernedTenantFqdn
                    IsString   = $Parameters.GovernedTenantFqdn -is [string]
                })
            return [pscustomobject]@{
                Member = $Parameters.GovernedTenantFqdn
                Status = 'Ready'
            }
        }
        $selectionParameters = @{
            Selection     = $_
            MasterFqdn    = 'master.example.com'
            ConfigPath    = 'C:\Config\governanceRelationships.json'
            CommonOptions = $script:CommonOpts
            HostUi        = (New-FakeHostUi -Answers @(''))
        }

        $outcome = Invoke-GovernanceToolkitSelection @selectionParameters

        $outcome.Handled | Should -BeTrue
        @($script:SequentialBindings | ForEach-Object { $_.Member }) |
            Should -Be @('member1.example.com', 'member2.example.com', 'member3.example.com')
        @($script:SequentialBindings | Where-Object { -not $_.IsString }).Count | Should -Be 0
    }

    It 'prompts interactively only for missing values when running from the menu loop' {
        $script:CapturedCall = $null
        Mock Invoke-GovernanceToolkitScript {
            $script:CapturedCall = $Parameters
            return @()
        }
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}

        $ui = New-FakeHostUi -Answers @('4', 'member2.example.com', '1', 'H', 'Q')
        $sessionParams = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @sessionParams *>&1

        $script:CapturedCall['GoverningTenantFqdn'] | Should -BeExactly 'master.example.com'
        $script:CapturedCall['GovernedTenantFqdn'] | Should -BeExactly 'member2.example.com'
        $script:CapturedCall['RelationshipStatus'] | Should -BeExactly 'Active'
        $ui.ReadCount | Should -Be 5
    }

    It 'discovers onboarding status before allowing only eligible candidates for option 1' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $candidates = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -MemberTenantId $script:MemberId -Status 'NotOnboarded' -Reason 'Neu'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -MemberTenantId '00000000-0000-0000-0000-0000000000b3' -Status 'PendingOnboarding' -PendingInitialRequestCount 1 -Reason 'Fortsetzen'
            New-GovernanceOnboardingCandidate -MemberName 'Member 3' -MemberTenantFqdn 'member3.example.com' -MemberTenantId '00000000-0000-0000-0000-0000000000b4' -Status 'AlreadyOnboarded' -ActiveRelationshipCount 1 -Reason 'Aktiv'
        )
        $script:OnboardingRoutingOrder = [System.Collections.Generic.List[string]]::new()
        Mock Write-GovernanceOnboardingCandidateSummary {
            $script:OnboardingRoutingOrder.Add('summary')
        }
        Mock Read-GovernanceOnboardingActionSelection {
            $script:OnboardingRoutingOrder.Add('action')
            'One'
        }
        Mock Read-GovernanceOnboardingMemberSelection {
            $script:OnboardingRoutingOrder.Add('member')
            @($Candidate | Where-Object Status -eq 'PendingOnboarding')
        }
        Mock Invoke-GovernanceToolkitScript {
            $script:OnboardingRoutingOrder.Add([string] $ScriptName)

            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return $candidates
            }

            New-GovernanceOnboardingResult -MemberName 'Member 2' -MemberTenantFqdn ([string] $Parameters.GovernedTenantFqdn) -MemberTenantId '00000000-0000-0000-0000-0000000000b3' -Status 'Onboarded'
        }

        $outcome = Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi)

        $outcome.Completed | Should -BeTrue
        @($outcome.Output | Where-Object Status -eq 'AlreadyOnboarded').Count | Should -Be 1
        @($outcome.Output | Where-Object Status -eq 'Onboarded').Count | Should -Be 1
        $script:OnboardingRoutingOrder[0] | Should -BeExactly 'Find-GovernanceTenantOnboardingCandidate.ps1'
        $script:OnboardingRoutingOrder[1] | Should -BeExactly 'summary'
        $script:OnboardingRoutingOrder[2] | Should -BeExactly 'action'
        $script:OnboardingRoutingOrder[3] | Should -BeExactly 'member'
        Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly -ParameterFilter {
            $ScriptName -eq 'Invoke-GovernanceTenantOnboarding.ps1' -and
            $Parameters.GovernedTenantFqdn -eq 'member2.example.com'
        }
    }

    It 'processes all eligible onboarding candidates sequentially through the focused script' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $script:OnboardedMembers = [System.Collections.Generic.List[string]]::new()
        $candidates = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'PendingOnboarding'
        )
        Mock Invoke-GovernanceToolkitScript {
            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return $candidates
            }

            $member = [string] $Parameters.GovernedTenantFqdn
            $script:OnboardedMembers.Add($member)
            New-GovernanceOnboardingResult -MemberName $member -MemberTenantFqdn $member -Status 'Onboarded'
        }
        Mock Read-GovernanceOnboardingActionSelection { 'All' }
        Mock Write-GovernanceOnboardingCandidateSummary {}

        $outcome = Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi)

        $outcome.Completed | Should -BeTrue
        @($script:OnboardedMembers) | Should -Be @('member1.example.com', 'member2.example.com')
        Should -Invoke Invoke-GovernanceToolkitScript -Times 2 -Exactly -ParameterFilter {
            $ScriptName -eq 'Invoke-GovernanceTenantOnboarding.ps1'
        }
    }

    It 'returns to the main menu from option 1 without executing onboarding on H' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        Mock Invoke-GovernanceToolkitScript {
            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return @(
                    New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
                )
            }

            throw 'Onboarding script must not run after H'
        }
        Mock Read-GovernanceOnboardingActionSelection { 'Back' }
        Mock Write-GovernanceOnboardingCandidateSummary {}

        $outcome = Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi)

        $outcome.Completed | Should -BeFalse
        @($outcome.Output).Count | Should -Be 0
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly -ParameterFilter {
            $ScriptName -eq 'Invoke-GovernanceTenantOnboarding.ps1'
        }
    }

    It 'reports a successful no-action completion when all configured Members are already onboarded' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        Mock Invoke-GovernanceToolkitScript {
            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return @(
                    New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -MemberTenantId $script:MemberId -Status 'AlreadyOnboarded' -ActiveRelationshipCount 1
                    New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -MemberTenantId '00000000-0000-0000-0000-0000000000b3' -Status 'AlreadyOnboarded' -ActiveRelationshipCount 2
                )
            }

            throw 'No onboarding action is expected.'
        }
        Mock Read-GovernanceOnboardingActionSelection { throw 'No onboarding submenu is expected.' }

        $captured = @(
            Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi) *>&1
        )
        $outcome = @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($outcome.Output).Count | Should -Be 2
        @($outcome.Output | Where-Object Status -eq 'AlreadyOnboarded').Count | Should -Be 2
        @($lines | Where-Object { $_ -like '*Alle konfigurierten Member sind bereits onboardet.*' }).Count |
            Should -Be 1
        @($lines | Where-Object { $_ -like '*Es ist keine Onboarding-Aktion erforderlich.*' }).Count |
            Should -Be 1
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly -ParameterFilter {
            $ScriptName -eq 'Invoke-GovernanceTenantOnboarding.ps1'
        }
    }

    It 'offers only numbered eligible onboarding candidates and accepts H without arbitrary FQDN input' {
        $candidate = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'AlreadyOnboarded'
        )
        $ui = New-FakeHostUi -Answers @('member2.example.com', 'H')

        $captured = @(Read-GovernanceOnboardingMemberSelection -Candidate $candidate -HostUi $ui *>&1)
        $selected = @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($selected | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $lines | Should -Contain '[1] Member 1 | member1.example.com | NotOnboarded'
        @($lines | Where-Object { $_ -like '*member2.example.com*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Bitte eine sichtbare Member-Nummer oder*' }).Count | Should -Be 1
    }

    It 'labels mixed all-candidate onboarding explicitly and offers pending resume only when applicable' {
        $candidate = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'PendingOnboarding'
        )
        $ui = New-FakeHostUi -Answers @('H')

        $captured = @(Read-GovernanceOnboardingActionSelection -Candidate $candidate -HostUi $ui *>&1)
        $choice = @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        $choice | Should -BeExactly 'Back'
        $lines | Should -Contain '[2] Alle noch nicht und ausstehend onboardbaren Member onboarden'
        $lines | Should -Contain '[3] Ausstehendes Onboarding fortsetzen'
        $lines | Should -Contain '[H] Zurück zum Hauptmenü'
    }
}

Describe 'Toolkit startup, PIM duration, header and Member selection' {
    BeforeEach {
        $script:StartupMembers = @('member1.example.com', 'member2.example.com', 'member3.example.com')
        $script:StartupRole = [pscustomobject]@{
            RoleName         = 'Tenant Governance Administrator'
            RoleDefinitionId = $script:TgaRoleId
            AssignmentType   = 'Activated'
            StartUtc         = [DateTime]::UtcNow.AddHours(-1)
            EndUtc           = [DateTime]::UtcNow.AddHours(3)
        }
        $script:StartupMasterSession = [pscustomobject]@{
            Account            = 'admin@master.example.com'
            Kind               = 'Master'
            TenantFqdn         = 'master.example.com'
            TenantId           = $script:MasterId
            RoleName           = 'Tenant Governance Administrator'
            RoleDefinitionId   = $script:TgaRoleId
            RoleStartUtc       = $script:StartupRole.StartUtc
            RoleEndUtc         = $script:StartupRole.EndUtc
            RoleExpirationUtc  = $script:StartupRole.EndUtc
            RoleAssignmentType = 'Activated'
            RoleAssignments    = @($script:StartupRole)
            RoleReady          = $true
            SignInCount        = 1
        }
        $script:StartupContext = [pscustomobject]@{
            GoverningTenantFqdn           = 'master.example.com'
            ConfigurationPath             = 'C:\Config\governanceRelationships.json'
            Engine                        = [pscustomobject]@{ Name = 'engine' }
            EngineModulePath              = 'C:\EngineStub'
            MasterSession                 = $script:StartupMasterSession
            MasterAccount                 = $script:StartupMasterSession.Account
            MasterSignInCount             = 1
            ConfiguredMembers             = $script:StartupMembers
            RoleActivationDurationHours   = 2
            RoleActivationDurationMinutes = 120
            ActiveRoles                   = @($script:StartupRole)
            GovernanceRoleIds             = @{}
        }
        $script:StartupCommonOptions = @{
            EngineModulePath            = 'C:\EngineStub'
            RoleActivationJustification = 'Toolkit-Test'
            RoleActivationTicketNumber  = ''
            RoleActivationTicketSystem  = ''
            RenewExpiringRole           = $true
            TimeoutMinutes              = 10
            LogPath                     = ''
            Diagnostic                  = $false
        }
    }

    AfterEach {
        Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue
    }

    It 'keeps Member account metadata in the persistent toolkit context without copying role state' {
        $global:GovernanceToolkitSessionContext = [pscustomobject]@{
            GoverningTenantFqdn          = 'master.example.com'
            MasterSession                = [pscustomobject]@{ TenantFqdn = 'master.example.com' }
            MemberAuthenticationContexts = @{}
        }
        $engine = [pscustomobject]@{ Name = 'engine' }
        $member = New-GovernanceSession -Kind Member -Engine $engine -TenantFqdn 'member2.example.com' -TenantId $script:MemberId -RequiredScopes @('User.Read')
        $member.Account = 'admin@member2.example.com'
        $member.RoleName = 'Tenant Governance Administrator'
        $member.RoleEndUtc = [datetime]::UtcNow.AddHours(1)
        $member.Claims = [pscustomobject]@{
            TenantId          = $script:MemberId
            HomeTenantId      = $script:MemberId
            Account           = $member.Account
            PreferredUsername = $member.Account
            ObjectId          = '00000000-0000-0000-0000-0000000000aa'
            ClientAppId       = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
            IssuedAt          = [datetime]::UtcNow.AddMinutes(-5)
            Expires           = [datetime]::UtcNow.AddMinutes(55)
        }
        Save-GovernanceAuthenticationContext -Session $member
        $script:GovernanceAuthenticationContexts = @{}

        $sameTenant = New-GovernanceSession -Kind Member -Engine $engine -TenantFqdn 'member2.example.com' -TenantId $script:MemberId -RequiredScopes @('User.Read')

        $global:GovernanceToolkitSessionContext.MemberAuthenticationContexts.ContainsKey("Member::$script:MemberId") | Should -BeTrue
        $sameTenant.AuthenticationContextState | Should -BeExactly 'Reused'
        $sameTenant.LoginHint | Should -BeExactly 'admin@member2.example.com'
        $sameTenant.RoleName | Should -BeExactly ''
        $sameTenant.RoleEndUtc | Should -BeNullOrEmpty
    }

    It 'uses a supplied PIM duration without prompting and converts the hours once to minutes in startup options' {
        $ui = New-FakeHostUi -Answers @()
        $hours = Read-GovernanceToolkitPimDurationHours -RequestedHours 4 -WasSupplied -HostUi $ui

        $hours | Should -Be 4
        $ui.ReadCount | Should -Be 0
        ($hours * 60) | Should -Be 240
    }

    It 'defines the PIM duration input once in Console.ps1 and binds it explicitly in the launcher callback' {
        $readerCommand = Get-Command -Name 'Read-GovernanceToolkitPimDurationHours' -CommandType Function
        $expectedConsolePath = (Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1') -replace '\\', '/'
        $actualConsolePath = $readerCommand.ScriptBlock.File -replace '\\', '/'
        $launcherText = [System.IO.File]::ReadAllText($script:LauncherPath)
        $launcherTokens = $null
        $launcherErrors = $null
        $launcherAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $script:LauncherPath,
            [ref] $launcherTokens,
            [ref] $launcherErrors
        )
        $consoleTokens = $null
        $consoleErrors = $null
        $consoleAst = [System.Management.Automation.Language.Parser]::ParseFile(
            (Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1'),
            [ref] $consoleTokens,
            [ref] $consoleErrors
        )
        $contextAst = $launcherAst.Find({
                param($Node)
                $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                $Node.Name -eq 'Initialize-GovernanceToolkitContext'
            }, $true)

        $launcherErrors | Should -BeNullOrEmpty
        $consoleErrors | Should -BeNullOrEmpty
        $actualConsolePath | Should -BeExactly $expectedConsolePath
        $contextAst.Body.Extent.Text | Should -Match 'Get-Command -Name ''Read-GovernanceToolkitPimDurationHours'''
        $contextAst.Body.Extent.Text | Should -Match 'Get-Command -Name ''Get-GovernanceToolkitSessionContext'''
        $contextAst.Body.Extent.Text | Should -Match 'Get-Command -Name ''Set-PlanValue'''
        $contextAst.Body.Extent.Text | Should -Match '& \$durationReader'
        $contextAst.Body.Extent.Text | Should -Match '& \$contextReader'
        $contextAst.Body.Extent.Text | Should -Match '& \$contextValueSetter'
        $launcherText.IndexOf("'Console.ps1'") | Should -BeLessThan $launcherText.IndexOf("'Pim.ps1'")
        @($launcherAst.FindAll({
                    param($Node)
                    $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $Node.Name -eq 'Read-GovernanceToolkitPimDurationHours'
                }, $true)).Count | Should -Be 0
        @($consoleAst.FindAll({
                    param($Node)
                    $Node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $Node.Name -eq 'Read-GovernanceToolkitPimDurationHours'
                }, $true)).Count | Should -Be 1
    }

    It 'resolves the real production duration reader in a clean pwsh process without global state' {
        $launcherPath = $script:LauncherPath.Replace("'", "''")
        $isolatedCode = @'
$ErrorActionPreference = 'Stop'
$launcher = '__LAUNCHER__'
$initialGlobalVisible = [bool](Get-Command Read-GovernanceToolkitPimDurationHours -CommandType Function -ErrorAction SilentlyContinue)

& {
    . $launcher -Action Q
    $readerCommand = Get-Command Read-GovernanceToolkitPimDurationHours -CommandType Function -ErrorAction Stop
    $provider = {
        & $readerCommand -RequestedHours 4 -WasSupplied
    }.GetNewClosure()

    function Invoke-IsolatedPimProvider {
        param([scriptblock] $Provider)

        & $Provider
    }

    $sourceText = [System.IO.File]::ReadAllText($launcher)
    Remove-Item -Path Function:\Read-GovernanceToolkitPimDurationHours -Force
    [pscustomobject]@{
        InitialGlobalVisible  = $initialGlobalVisible
        ReaderVisibleInPim    = [bool](Get-Command Read-GovernanceToolkitPimDurationHours -CommandType Function -ErrorAction SilentlyContinue)
        ReaderSource          = $readerCommand.ScriptBlock.File
        ConsoleBeforePim      = $sourceText.IndexOf("'Console.ps1'") -lt $sourceText.IndexOf("'Pim.ps1'")
        CallbackValue         = Invoke-IsolatedPimProvider -Provider $provider
    } | ConvertTo-Json -Compress
}
'@
        $isolatedCode = $isolatedCode.Replace('__LAUNCHER__', $launcherPath)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($isolatedCode))
        $processOutput = & pwsh -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1
        $exitCode = $LASTEXITCODE

        $exitCode | Should -Be 0
        $isolatedResult = ($processOutput | Out-String).Trim() | ConvertFrom-Json
        $expectedConsolePath = (Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1') -replace '\\', '/'
        $isolatedResult.InitialGlobalVisible | Should -BeFalse
        $isolatedResult.ReaderVisibleInPim | Should -BeFalse
        (($isolatedResult.ReaderSource -replace '\\', '/')) | Should -BeExactly $expectedConsolePath
        $isolatedResult.ConsoleBeforePim | Should -BeTrue
        $isolatedResult.CallbackValue | Should -Be 4
    }

    It 'isolates Member account expectations by canonical tenant ID in a clean pwsh process' {
        $launcherPath = $script:LauncherPath.Replace("'", "''")
        $isolatedCode = @'
$ErrorActionPreference = 'Stop'
$launcher = '__LAUNCHER__'
$initialGlobalContext = [bool](Get-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue)

& {
    . $launcher -Action Q
    Reset-GovernanceRunState
    $engine = [pscustomobject]@{ Name = 'engine' }
    $member2Id = '0abf2c12-afae-4eec-928f-c24449740bc5'
    $member1Id = '71eb790d-02b5-42d7-9f96-56bce0ba5f49'
    $masterId = 'eb4c6179-22d7-4a47-8c17-37a039a639a6'
    $member2 = New-GovernanceSession -Kind Member -Engine $engine -TenantFqdn 'm365x61557987.onmicrosoft.com' -TenantId $member2Id -RequiredScopes @('User.Read')
    $member2.Account = 'AdeleV@M365x61557987.OnMicrosoft.com'
    $member2.RoleName = 'Tenant Governance Administrator'
    $member2.RoleEndUtc = [datetime]::UtcNow.AddHours(1)
    $member2.Claims = [pscustomobject]@{
        TenantId          = $member2Id
        HomeTenantId      = $member2Id
        Account           = $member2.Account
        PreferredUsername = $member2.Account
        ObjectId          = '00000000-0000-0000-0000-0000000000aa'
        ClientAppId       = '14d82eec-204b-4c2f-b7e8-296a70dab67e'
        IssuedAt          = [datetime]::UtcNow.AddMinutes(-5)
        Expires           = [datetime]::UtcNow.AddMinutes(55)
        Wids              = @('aaaaaaaa-0000-4000-8000-000000000001')
        Scopes            = @('User.Read')
    }
    Save-GovernanceAuthenticationContext -Session $member2

    $member2Again = New-GovernanceSession -Kind Member -Engine $engine -TenantFqdn 'm365x61557987.onmicrosoft.com' -TenantId $member2Id -RequiredScopes @('User.Read')
    $member1 = New-GovernanceSession -Kind Member -Engine $engine -TenantFqdn 'm365b494960.onmicrosoft.com' -TenantId $member1Id -RequiredScopes @('User.Read')
    $master = New-GovernanceSession -Kind Master -Engine $engine -TenantFqdn '6hys28.onmicrosoft.com' -TenantId $masterId -RequiredScopes @('User.Read')
    $stored = Get-GovernanceAuthenticationContext -SessionKey $member2Again.SessionKey

    [pscustomobject]@{
        InitialGlobalContext = $initialGlobalContext
        Member2Key           = $member2.SessionKey
        Member2AgainKey      = $member2Again.SessionKey
        Member2Hint          = $member2Again.LoginHint
        Member2RoleCopied    = -not [string]::IsNullOrWhiteSpace([string] $member2Again.RoleName)
        Member1Key           = $member1.SessionKey
        Member1Hint          = $member1.LoginHint
        Member1State         = $member1.AuthenticationContextState
        MasterKey            = $master.SessionKey
        StoredProperties     = @($stored.PSObject.Properties.Name)
    } | ConvertTo-Json -Depth 5 -Compress
}
'@
        $isolatedCode = $isolatedCode.Replace('__LAUNCHER__', $launcherPath)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($isolatedCode))
        $processOutput = & pwsh -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1
        $exitCode = $LASTEXITCODE

        $exitCode | Should -Be 0
        $isolatedResult = ($processOutput | Out-String).Trim() | ConvertFrom-Json
        $isolatedResult.InitialGlobalContext | Should -BeFalse
        $isolatedResult.Member2Key | Should -BeExactly 'Member::0abf2c12-afae-4eec-928f-c24449740bc5'
        $isolatedResult.Member2AgainKey | Should -BeExactly $isolatedResult.Member2Key
        $isolatedResult.Member2Hint | Should -BeExactly 'AdeleV@M365x61557987.OnMicrosoft.com'
        $isolatedResult.Member2RoleCopied | Should -BeFalse
        $isolatedResult.Member1Key | Should -BeExactly 'Member::71eb790d-02b5-42d7-9f96-56bce0ba5f49'
        $isolatedResult.Member1Hint | Should -BeExactly ''
        $isolatedResult.Member1State | Should -BeExactly 'New'
        $isolatedResult.MasterKey | Should -BeExactly 'Master::eb4c6179-22d7-4a47-8c17-37a039a639a6'
        @($isolatedResult.StoredProperties | Where-Object {
                $_ -match 'AccessToken|RefreshToken|Authorization'
            }).Count | Should -Be 0
    }

    It 'loads ForceAccountSelection from the deployed AzureApiEngine module and uses Prompt.SelectAccount in source' {
        $modulePath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'AzureApiEngine\AzureApiEngine.psd1'
        $engineRoot = Join-Path -Path (Split-Path -Path $script:RelationshipsRoot -Parent | Split-Path -Parent) -ChildPath 'azureapiengine-main@39321808e97'
        $engineSourcePath = Join-Path -Path $engineRoot -ChildPath 'src\AzureApiEngine\Core\MultiTenantMsalProvider.cs'
        $commandSourcePath = Join-Path -Path $engineRoot -ChildPath 'src\AzureApiEngine\Commands\ConnectAzureApiEngineCommand.cs'
        $escapedModulePath = $modulePath.Replace("'", "''")
        $isolatedCode = @'
$ErrorActionPreference = 'Stop'
Import-Module '__MODULE__' -Force
$command = Get-Command Connect-AzureApiEngine -ErrorAction Stop
[pscustomobject]@{
    ForceAccountSelection = $command.Parameters.ContainsKey('ForceAccountSelection')
    LoginHint             = $command.Parameters.ContainsKey('LoginHint')
} | ConvertTo-Json -Compress
'@
        $isolatedCode = $isolatedCode.Replace('__MODULE__', $escapedModulePath)
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($isolatedCode))
        $processOutput = & pwsh -NoProfile -NonInteractive -EncodedCommand $encoded 2>&1
        $exitCode = $LASTEXITCODE

        $exitCode | Should -Be 0
        $moduleResult = ($processOutput | Out-String).Trim() | ConvertFrom-Json
        $moduleResult.ForceAccountSelection | Should -BeTrue
        $moduleResult.LoginHint | Should -BeTrue

        $source = [System.IO.File]::ReadAllText($engineSourcePath)
        $source | Should -Match 'forceAccountSelection'
        $source | Should -Match 'interactive\s*=\s*interactive\.WithPrompt\(Prompt\.SelectAccount\)'
        $source | Should -Match 'SelectCachedAccount\(accounts, loginHint, forceAccountSelection\)'
        $commandSource = [System.IO.File]::ReadAllText($commandSourcePath)
        $commandSource | Should -Match 'SwitchParameter ForceAccountSelection'
        $commandSource | Should -Match '(?s)AcquireInteractiveAsync\(.*LoginHint,\s*ForceAccountSelection\.IsPresent'
    }

    It 'accepts every whole PIM duration from 1 through 8' -ForEach @(1, 2, 3, 4, 5, 6, 7, 8) {
        $ui = New-FakeHostUi -Answers @([string] $_)

        Read-GovernanceToolkitPimDurationHours -HostUi $ui | Should -Be $_
        $ui.ReadCount | Should -Be 1
    }

    It 'never reads from the console for a missing duration in direct non-interactive execution' {
        Mock Test-InteractiveHost { return $false }

        {
            Read-GovernanceToolkitPimDurationHours
        } | Should -Throw -ExpectedMessage '*-RoleActivationDurationHours*'
    }

    It 'validates a supplied PIM duration only when the activation resolver requests it' -ForEach @('0', '9', '2,5') {
        {
            Read-GovernanceToolkitPimDurationHours -RequestedHours $_ -WasSupplied
        } | Should -Throw -ExpectedMessage "*Ungültige PIM-Aktivierungsdauer*"
    }

    It 'prompts with the exact German PIM-duration text, repeats invalid values and accepts the 2-hour default on empty input' {
        $script:CapturedMessages = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log {
            $script:CapturedMessages.Add([string] $Message)
        }

        $invalidUi = New-FakeHostUi -Answers @('0', '2,5', '8')
        $hours = Read-GovernanceToolkitPimDurationHours -HostUi $invalidUi
        $hours | Should -Be 8
        @($script:CapturedMessages | Where-Object { $_ -eq 'Dauer der PIM-Rollenaktivierung in Stunden [Standard: 2, Maximum: 8]:' }).Count | Should -Be 3
        $invalidUi.ReadCount | Should -Be 3

        $defaultUi = New-FakeHostUi -Answers @('')
        (Read-GovernanceToolkitPimDurationHours -HostUi $defaultUi) | Should -Be 2
        $defaultUi.ReadCount | Should -Be 1
    }

    It 'normalizes a tenant configuration directory to governanceRelationships.json' {
        $root = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('config-' + [guid]::NewGuid().ToString('N'))
        $file = Join-Path -Path $root -ChildPath 'governanceRelationships.json'
        $null = New-Item -ItemType Directory -Path $root
        [System.IO.File]::WriteAllText($file, '{}', [System.Text.UTF8Encoding]::new($false))

        try {
            (Resolve-GovernanceConfigurationFilePath -ConfigurationPath $root) | Should -BeExactly $file
        }
        finally {
            Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'authenticates Master001, writes the authenticated header and only then enters the menu' {
        $script:StartupSequence = [System.Collections.Generic.List[string]]::new()
        Mock Initialize-GovernanceToolkitContext {
            $script:StartupSequence.Add('authenticate-master')
            $script:StartupContext
        }
        Mock Read-GovernanceToolkitPimDurationHours { throw 'duration prompt must remain deferred' }
        Mock Write-GovernanceToolkitHeader {
            $script:StartupSequence.Add('write-header')
        }
        Mock Show-GovernanceToolkitMenu {
            $script:StartupSequence.Add('show-menu')
        }
        Mock Stop-GovernanceToolkitContext {}

        $ui = New-FakeHostUi -Answers @('Q')
        $sessionParams = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\\Config'
            RoleActivationDurationHours = 4
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @sessionParams *>&1

        $script:StartupSequence | Should -Be @('authenticate-master', 'write-header', 'show-menu')
        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Read-GovernanceToolkitPimDurationHours -Times 0 -Exactly
        $global:GovernanceToolkitSessionContext | Should -Be $script:StartupContext
    }

    It 'authenticates before asking for a duration when the selected role actually requires activation' {
        $script:StartupSequence = [System.Collections.Generic.List[string]]::new()
        Mock Read-GovernanceToolkitPimDurationHours {
            $script:StartupSequence.Add('duration-prompt')
            2
        }
        Mock Initialize-GovernanceToolkitContext {
            $script:StartupSequence.Add('authenticate-and-inspect-role')
            $null = Read-GovernanceToolkitPimDurationHours -RequestedHours '' -HostUi $HostUi
            $script:StartupSequence.Add('activate-role')
            $context = $script:StartupContext.PSObject.Copy()
            $context.RoleActivationDurationHours = 2
            $context.RoleActivationDurationMinutes = 120
            $context
        }
        Mock Write-GovernanceToolkitHeader {
            $script:StartupSequence.Add('write-header')
        }
        Mock Show-GovernanceToolkitMenu {
            $script:StartupSequence.Add('show-menu')
        }
        Mock Stop-GovernanceToolkitContext {}
        $ui = New-FakeHostUi -Answers @('Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config'
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }

        $null = Start-GovernanceToolkitSession @parameters *>&1

        $script:StartupSequence |
            Should -Be @('authenticate-and-inspect-role', 'duration-prompt', 'activate-role', 'write-header', 'show-menu')
        Should -Invoke Read-GovernanceToolkitPimDurationHours -Times 1 -Exactly
    }

    It 'does not ask for or validate a supplied duration when no activation is required' -ForEach @('4', '9', '2,5') {
        Mock Read-GovernanceToolkitPimDurationHours { throw 'duration resolver must not run' }
        Mock Initialize-GovernanceToolkitContext { $script:StartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Stop-GovernanceToolkitContext {}
        $ui = New-FakeHostUi -Answers @('Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config'
            RoleActivationDurationHours = $_
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }

        { Start-GovernanceToolkitSession @parameters } | Should -Not -Throw

        Should -Invoke Read-GovernanceToolkitPimDurationHours -Times 0 -Exactly
    }

    It 'offers retry or exit and never shows the menu after an unrecovered Master authentication failure' {
        Mock Initialize-GovernanceToolkitContext { throw 'Master token failed' }
        Mock Write-GovernanceToolkitHeader {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Stop-GovernanceToolkitContext {}

        $ui = New-FakeHostUi -Answers @('Q')
        $sessionParams = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\\Config'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $failureOutput = @(Start-GovernanceToolkitSession @sessionParams *>&1)

        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Write-GovernanceToolkitHeader -Times 0 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 0 -Exactly
        $ui.ReadCount | Should -Be 1
        $failureText = ($failureOutput | ForEach-Object { [string] $_ }) -join ' '
        $failureText | Should -Match 'Master-Authentifizierung/Rollenaktivierung'
        $failureText | Should -Match "Tenant 'master\.example\.com'"
        $failureText | Should -Match 'Master token failed'
    }

    It 'retries failed Master authentication and displays the menu only after the second attempt succeeds' {
        $script:InitializationAttempt = 0
        Mock Initialize-GovernanceToolkitContext {
            $script:InitializationAttempt++
            if ($script:InitializationAttempt -eq 1) {
                throw 'Transient sign-in failure'
            }
            $script:StartupContext
        }
        Mock Write-GovernanceToolkitHeader {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Stop-GovernanceToolkitContext {}

        $ui = New-FakeHostUi -Answers @('R', 'Q')
        $sessionParams = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\\Config'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @sessionParams *>&1

        Should -Invoke Initialize-GovernanceToolkitContext -Times 2 -Exactly
        Should -Invoke Write-GovernanceToolkitHeader -Times 1 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 1 -Exactly
    }

    It 'preserves the original ErrorRecord and builds diagnostic fields from actually available values' {
        $inner = [System.InvalidOperationException]::new('Inner diagnostic detail Bearer offline-secret-token')
        $exception = [System.InvalidOperationException]::new('Die Eigenschaft Count kann in diesem Objekt nicht gefunden werden.', $inner)
        $errorRecord = [System.Management.Automation.ErrorRecord]::new(
            $exception,
            'CountMissing',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            'master.example.com'
        )

        $diagnostic = New-GovernanceDiagnosticRecord -ErrorRecord $errorRecord -Operation 'PIM-Rollen prüfen' -BusinessStep 'Erforderliche Master-Rolle sicherstellen' -Tenant '6hys28.onmicrosoft.com'

        [object]::ReferenceEquals($diagnostic.ErrorRecord, $errorRecord) | Should -BeTrue
        [object]::ReferenceEquals($diagnostic.Exception, $exception) | Should -BeTrue
        $diagnostic.Operation | Should -BeExactly 'PIM-Rollen prüfen'
        $diagnostic.BusinessStep | Should -BeExactly 'Erforderliche Master-Rolle sicherstellen'
        $diagnostic.Tenant | Should -BeExactly '6hys28.onmicrosoft.com'
        $diagnostic.ErrorType | Should -BeExactly 'System.InvalidOperationException'
        $diagnostic.ConciseMessage | Should -BeLike '*Eigenschaft Count*'
        $diagnostic.ExceptionText | Should -Match 'Inner diagnostic detail'
        $diagnostic.ExceptionText | Should -Not -Match 'offline-secret-token'
        $diagnostic.CorrelationId | Should -BeNullOrEmpty
        $diagnostic.RequestId | Should -BeNullOrEmpty
    }

    It 'captures actual script line and ScriptStackTrace from a caught PowerShell failure when available' {
        $caught = $null
        try {
            throw 'Die Eigenschaft Count kann in diesem Objekt nicht gefunden werden.'
        }
        catch {
            $caught = $_
        }

        $diagnostic = New-GovernanceDiagnosticRecord -ErrorRecord $caught -Operation 'PIM-Rollen prüfen' -BusinessStep 'Erforderliche Master-Rolle sicherstellen' -Tenant '6hys28.onmicrosoft.com'

        $diagnostic.ErrorPosition | Should -Match 'GovernanceToolkit\.Tests\.ps1'
        $diagnostic.ScriptStackTrace | Should -Match '<ScriptBlock>'
    }

    It 'removes authorization headers and secret fields before displaying diagnostic exception text' {
        $sanitized = Protect-SensitiveText -Value @'
Authorization: Bearer eyJsecret.header.payload
access_token=plaintext-access-token
client_secret="plaintext-secret"
'@

        $sanitized | Should -Not -Match 'plaintext-access-token|plaintext-secret|eyJsecret'
        $sanitized | Should -Match 'Authorization: <redacted>'
        $sanitized | Should -Match 'access_token: <redacted>'
        $sanitized | Should -Match 'client_secret: <redacted>'
    }

    It 'extracts only correlation and request IDs that are actually present in the ErrorRecord' {
        $record = [System.Management.Automation.ErrorRecord]::new(
            [System.InvalidOperationException]::new('Graph failed (request-id: request-123, correlation-id: correlation-456)'),
            'GraphFailed',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null
        )

        $correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $record

        $correlation.RequestId | Should -BeExactly 'request-123'
        $correlation.CorrelationId | Should -BeExactly 'correlation-456'
    }

    It 'opens diagnostic details on D, returns to the same prompt on B and retries on R' {
        $exception = [System.InvalidOperationException]::new('Die Eigenschaft Count kann in diesem Objekt nicht gefunden werden.')
        $record = [System.Management.Automation.ErrorRecord]::new(
            $exception,
            'CountMissing',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            'member.example.com'
        )
        $diagnostic = New-GovernanceDiagnosticRecord -ErrorRecord $record -Operation 'PIM-Rollen prüfen' -BusinessStep 'Erforderliche Master-Rolle sicherstellen' -Tenant '6hys28.onmicrosoft.com'
        $ui = New-FakeHostUi -Answers @('D', 'B', 'R')

        $output = @(Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnostic -HostUi $ui *>&1)
        $choice = @($output | Where-Object { $_ -is [string] }) | Select-Object -Last 1
        $lines = @(Get-CapturedConsoleLines -Output $output)
        $joined = $lines -join [Environment]::NewLine

        $choice | Should -BeExactly 'Retry'
        $lines | Should -Contain '[D] Diagnosedetails anzeigen'
        $lines | Should -Contain '[R] Vorgang erneut versuchen'
        $lines | Should -Contain '[H] Zurück zum Hauptmenü'
        $joined | Should -Not -Match '(?m)^\[Q\] Toolkit beenden$'
        $joined | Should -Match 'DIAGNOSEDETAILS'
        $joined | Should -Match 'Ausnahmetyp:\s+System\.InvalidOperationException'
        $joined | Should -Match 'Drücken Sie \[B\], um zur Fehlerauswahl zurückzukehren\.'
        $ui.ReadCount | Should -Be 3
    }

    It 'uses Q only for initial Master failures and H for failures after menu startup' {
        $record = [System.Management.Automation.ErrorRecord]::new(
            [System.InvalidOperationException]::new('Master error'),
            'MasterError',
            [System.Management.Automation.ErrorCategory]::AuthenticationError,
            'master.example.com'
        )
        $diagnostic = New-GovernanceDiagnosticRecord -ErrorRecord $record -Operation 'Master-Authentifizierung' -BusinessStep 'Master-Rolle sicherstellen' -Tenant 'master.example.com'

        $initialUi = New-FakeHostUi -Answers @('Q')
        $initialOutput = @(Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnostic -InitialMasterAuthentication -HostUi $initialUi *>&1)
        $initialLines = @(Get-CapturedConsoleLines -Output $initialOutput)
        @($initialOutput | Where-Object { $_ -is [string] })[-1] | Should -BeExactly 'ExitToolkit'
        $initialLines | Should -Contain '[Q] Toolkit beenden'
        $initialLines | Should -Not -Contain '[H] Zurück zum Hauptmenü'

        $menuUi = New-FakeHostUi -Answers @('H')
        $menuOutput = @(Invoke-GovernanceErrorDecision -DiagnosticRecord $diagnostic -HostUi $menuUi *>&1)
        $menuLines = @(Get-CapturedConsoleLines -Output $menuOutput)
        @($menuOutput | Where-Object { $_ -is [string] })[-1] | Should -BeExactly 'ReturnToMenu'
        $menuLines | Should -Contain '[H] Zurück zum Hauptmenü'
        $menuLines | Should -Not -Contain '[Q] Toolkit beenden'
    }

    It 'retries a failed menu operation on R without restarting the Master session or the toolkit menu' {
        $script:MenuOperationAttempts = 0
        Mock Initialize-GovernanceToolkitContext { $script:StartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Invoke-GovernanceToolkitSelection {
            if ($Selection -eq 'Q') {
                return [pscustomobject]@{ Quit = $true; Handled = $true; Output = @() }
            }

            $script:MenuOperationAttempts++

            if ($script:MenuOperationAttempts -eq 1) {
                $errorRecord = [System.Management.Automation.ErrorRecord]::new(
                    [System.InvalidOperationException]::new('Template comparison failed'),
                    'ComparisonFailed',
                    [System.Management.Automation.ErrorCategory]::InvalidOperation,
                    'master.example.com'
                )
                Register-GovernanceOperationError -ErrorRecord $errorRecord -Tenant 'master.example.com'
                return [pscustomobject]@{
                    Quit    = $false
                    Handled = $true
                    Output  = @([pscustomobject]@{ Member = 'member1.example.com'; Status = 'Failed'; Message = 'Template comparison failed' })
                }
            }

            return [pscustomobject]@{ Quit = $false; Handled = $true; Output = @([pscustomobject]@{ Status = 'Ready' }) }
        }

        $ui = New-FakeHostUi -Answers @('5', 'R', 'H', 'Q')
        $params = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @params *>&1

        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 3 -Exactly
        $script:MenuOperationAttempts | Should -Be 2
    }

    It 'returns to the main menu on H after a post-start operation error' {
        Mock Initialize-GovernanceToolkitContext { $script:StartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Show-GovernanceOperationCompletion {}
        Mock Invoke-GovernanceToolkitSelection {
            if ($Selection -eq 'Q') {
                return [pscustomobject]@{ Quit = $true; Handled = $true; Output = @() }
            }

            throw 'Template comparison failed'
        }

        $ui = New-FakeHostUi -Answers @('5', 'H', 'Q')
        $params = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @params *>&1

        Should -Invoke Invoke-GovernanceToolkitSelection -Times 2 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'renders role name and activation period as separate fields and renders permanent assignments distinctly' {
        $temporaryContext = $script:StartupContext
        $permanentRole = [pscustomobject]@{
            RoleName         = 'Global Administrator'
            RoleDefinitionId = '00000000-0000-0000-0000-0000000000d3'
            AssignmentType   = 'Assigned'
            StartUtc         = [DateTime]::UtcNow.AddYears(-1)
            EndUtc           = $null
        }
        $temporaryContext.MasterSession.RoleAssignments = @($script:StartupRole, $permanentRole)

        $captured = Write-GovernanceToolkitHeader -SessionContext $temporaryContext -PowerShellVersion '7.6.10' *>&1
        $lines = @(Get-CapturedConsoleLines -Output $captured)
        $joined = $lines -join [Environment]::NewLine

        $joined | Should -Match 'PowerShell 7\.6\.10 .* Verbunden: admin@master\.example\.com'
        $lines | Should -Contain 'Master-Tenant: master.example.com'
        $lines | Should -Contain 'Aktive Rolle: Tenant Governance Administrator'
        $lines | Should -Contain 'Aktive Rolle: Global Administrator'
        $lines | Should -Contain 'Zuweisung: Dauerhaft aktiv'
        @($lines | Where-Object { $_ -like 'Aktivierungszeit: *–* Uhr' }).Count | Should -Be 1
        $joined | Should -Not -Match '(?i)PIM-Rolle:\s*\d{2}:\d{2}'
    }

    It 'renders PIM activation and the shorter access-token lifetime as separate role status lines' {
        $roleStart = [DateTime]::UtcNow
        $roleEnd = $roleStart.AddHours(4)
        $tokenEnd = [DateTime]::UtcNow.AddMinutes(81)
        $session = [pscustomobject]@{
            Claims       = [pscustomobject]@{ Expires = $tokenEnd }
            RoleStartUtc = $roleStart
            RoleEndUtc   = $roleEnd
        }

        $statusParameters = @{
            RoleEntry = [pscustomobject]@{ RoleName = 'Tenant Governance Administrator' }
            State     = 'neu aktiviert'
            Session   = $session
        }
        $captured = Write-GovernanceRoleReadyStatus @statusParameters *>&1
        $lines = @(Get-CapturedConsoleLines -Output $captured)
        $plainLines = @($lines | ForEach-Object { $_.Trim() })
        $startText = $roleStart.ToLocalTime().ToString('HH:mm')
        $endText = $roleEnd.ToLocalTime().ToString('HH:mm')

        @($plainLines | Where-Object { $_ -match "Rolle 'Tenant Governance Administrator' aktiviert\." }).Count |
            Should -Be 1
        $plainLines | Should -Contain "Rollenaktivierung: $startText–$endText Uhr"
        @($plainLines | Where-Object { $_ -match '^Aktuelles Token gültig für weitere (80|81) Minuten\.$' }).Count |
            Should -Be 1
        ($plainLines -join [Environment]::NewLine) | Should -Not -Match '(?i)Restlaufzeit|begrenzt durch: Token'
    }

    It 'selects one configured Member or all configured Members without inventing unknown Tenant values' {
        $allUi = New-FakeHostUi -Answers @('')
        $allMembers = @(Select-GovernanceToolkitMember -ConfiguredMember $script:StartupMembers -HostUi $allUi)
        $allMembers | Should -Be $script:StartupMembers
        $allUi.ReadCount | Should -Be 1

        $oneUi = New-FakeHostUi -Answers @(' member2.example.com ')
        @(Select-GovernanceToolkitMember -ConfiguredMember $script:StartupMembers -HostUi $oneUi) | Should -Be @('member2.example.com')

        { Select-GovernanceToolkitMember -ConfiguredMember $script:StartupMembers -RequestedMember @('unknown.example.com') -HostUi $oneUi } |
            Should -Throw -ExpectedMessage '*steht nicht in der geladenen Konfiguration*'
    }

    It 'states that Enter selects all configured Members and still selects one entered FQDN' {
        $script:MemberPromptMessages = [System.Collections.Generic.List[string]]::new()
        Mock Write-Log {
            $script:MemberPromptMessages.Add([string] $Message)
        }
        $allUi = New-FakeHostUi -Answers @('')
        $oneUi = New-FakeHostUi -Answers @(' member2.example.com ')

        @(Select-GovernanceToolkitMember -ConfiguredMember $script:StartupMembers -HostUi $allUi) |
            Should -Be $script:StartupMembers
        @(Select-GovernanceToolkitMember -ConfiguredMember $script:StartupMembers -HostUi $oneUi) |
            Should -Be @('member2.example.com')

        $script:MemberPromptMessages | Should -Contain 'Mit [Enter] werden alle konfigurierten Member verarbeitet:'
        $script:MemberPromptMessages | Should -Contain 'Member-Tenant-FQDN eingeben.'
        ($script:MemberPromptMessages -join [Environment]::NewLine) |
            Should -Not -Match 'Leer lassen, um alle konfigurierten Member zu verarbeiten:'
    }

    It 'option 9 passes the entered configured Member as exactly one scalar FQDN' {
        $global:GovernanceToolkitSessionContext = [pscustomobject]@{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = 'C:\Config\governanceRelationships.json'
            MasterSession       = [pscustomobject]@{}
            ConfiguredMembers   = @('member1.example.com', 'member2.example.com')
        }
        $script:Option9Binding = $null
        Mock Invoke-GovernanceToolkitScript {
            $script:Option9Binding = [pscustomobject]@{
                ScriptName = $ScriptName
                Value      = $Parameters.GovernedTenantFqdn
                Type       = $Parameters.GovernedTenantFqdn.GetType().FullName
                IsArray    = $Parameters.GovernedTenantFqdn -is [array]
                IsObject   = $Parameters.GovernedTenantFqdn -is [pscustomobject]
            }
            return [pscustomobject]@{
                Member = $Parameters.GovernedTenantFqdn
                Status = 'Ready'
            }
        }
        $selectionParameters = @{
            Selection     = '9'
            MasterFqdn    = 'master.example.com'
            MemberFqdn    = @('member2.example.com')
            ConfigPath    = 'C:\Config\governanceRelationships.json'
            CommonOptions = $script:StartupCommonOptions
            HostUi        = (New-FakeHostUi -Answers @())
        }

        $outcome = Invoke-GovernanceToolkitSelection @selectionParameters

        $outcome.Handled | Should -BeTrue
        $script:Option9Binding.ScriptName | Should -BeExactly 'Remove-GovernanceRelationshipCandidate.ps1'
        $script:Option9Binding.Type | Should -BeExactly 'System.String'
        $script:Option9Binding.Value | Should -BeExactly 'member2.example.com'
        $script:Option9Binding.IsArray | Should -BeFalse
        $script:Option9Binding.IsObject | Should -BeFalse
    }

    It 'option 9 rejects an unknown Member before invoking the termination script' {
        $global:GovernanceToolkitSessionContext = [pscustomobject]@{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = 'C:\Config\governanceRelationships.json'
            MasterSession       = [pscustomobject]@{}
            ConfiguredMembers   = @('member1.example.com', 'member2.example.com')
        }
        Mock Invoke-GovernanceToolkitScript {}
        $selectionParameters = @{
            Selection     = '9'
            MasterFqdn    = 'master.example.com'
            MemberFqdn    = @('unknown.example.com')
            CommonOptions = $script:StartupCommonOptions
            HostUi        = (New-FakeHostUi -Answers @())
        }

        { Invoke-GovernanceToolkitSelection @selectionParameters } |
            Should -Throw -ExpectedMessage '*steht nicht in der geladenen Konfiguration*'

        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'option 9 processes an empty selection through every configured Member with one scalar FQDN each' {
        $global:GovernanceToolkitSessionContext = [pscustomobject]@{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = 'C:\Config\governanceRelationships.json'
            MasterSession       = [pscustomobject]@{}
            ConfiguredMembers   = @('member1.example.com', 'member2.example.com', 'member3.example.com')
        }
        $script:Option9Bindings = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $script:Option9Bindings.Add([pscustomobject]@{
                    Value = $Parameters.GovernedTenantFqdn
                    Type  = $Parameters.GovernedTenantFqdn.GetType().FullName
                })
            return [pscustomobject]@{
                Member = $Parameters.GovernedTenantFqdn
                Status = 'Ready'
            }
        }
        $selectionParameters = @{
            Selection     = '9'
            MasterFqdn    = 'master.example.com'
            ConfigPath    = 'C:\Config\governanceRelationships.json'
            CommonOptions = $script:StartupCommonOptions
            HostUi        = (New-FakeHostUi -Answers @(''))
        }

        $outcome = Invoke-GovernanceToolkitSelection @selectionParameters

        $outcome.Handled | Should -BeTrue
        @($script:Option9Bindings | ForEach-Object { $_.Value }) |
            Should -Be @('member1.example.com', 'member2.example.com', 'member3.example.com')
        @($script:Option9Bindings | ForEach-Object { $_.Type }) |
            Should -Be @('System.String', 'System.String', 'System.String')
    }

    It 'option 9 handles a configuration containing exactly one Member as one invocation' {
        $global:GovernanceToolkitSessionContext = [pscustomobject]@{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = 'C:\Config\governanceRelationships.json'
            MasterSession       = [pscustomobject]@{}
            ConfiguredMembers   = @('member1.example.com')
        }
        $script:Option9SingleBindings = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $script:Option9SingleBindings.Add($Parameters.GovernedTenantFqdn)
            return [pscustomobject]@{
                Member = $Parameters.GovernedTenantFqdn
                Status = 'Ready'
            }
        }
        $selectionParameters = @{
            Selection     = '9'
            MasterFqdn    = 'master.example.com'
            CommonOptions = $script:StartupCommonOptions
            HostUi        = (New-FakeHostUi -Answers @(''))
        }

        $null = Invoke-GovernanceToolkitSelection @selectionParameters

        $script:Option9SingleBindings.ToArray() | Should -Be @('member1.example.com')
        $script:Option9SingleBindings[0] | Should -BeOfType [string]
    }

    It 'preserves operation output without Status in the sequential Member dispatcher' {
        $relationship = [pscustomobject]@{ Id = 'rel-1'; PolicyId = 'tpl-1'; MemberTenantId = $script:MemberId }
        Mock Invoke-GovernanceToolkitScript { $relationship }

        $output = @(
            Invoke-GovernanceToolkitMemberScript -ScriptName 'Get-GovernanceRelationship.ps1' -SelectedMember @('member1.example.com') -Parameters @{ GoverningTenantFqdn = 'master.example.com' }
        )

        $output.Count | Should -Be 1
        $output[0].Id | Should -BeExactly 'rel-1'
        $output[0].PSObject.Properties['Status'] | Should -BeNullOrEmpty
    }

    It 'passes one scalar FQDN to each sequential focused operation for <_>' -ForEach @(
        'Compare-GovernanceRelationship.ps1'
        'New-GovernanceRelationshipRequest.ps1'
        'Approve-GovernanceRelationshipRequest.ps1'
        'Find-GovernanceRelationshipCandidate.ps1'
        'Remove-GovernanceRelationshipCandidate.ps1'
    ) {
        $script:CapturedMemberBindings = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $script:CapturedMemberBindings.Add([pscustomobject]@{
                    ScriptName = $ScriptName
                    Value      = $Parameters.GovernedTenantFqdn
                    Type       = $Parameters.GovernedTenantFqdn.GetType().FullName
                    IsArray    = $Parameters.GovernedTenantFqdn -is [array]
                    IsObject   = $Parameters.GovernedTenantFqdn -is [pscustomobject]
                })
            return [pscustomobject]@{ Member = $Parameters.GovernedTenantFqdn; Status = 'Ready' }
        }

        $memberParameters = @{
            ScriptName     = $_
            SelectedMember = @('member2.example.com')
            Parameters     = @{ GoverningTenantFqdn = 'master.example.com' }
        }
        $output = @(Invoke-GovernanceToolkitMemberScript @memberParameters)

        $output.Count | Should -Be 1
        $script:CapturedMemberBindings.Count | Should -Be 1
        $script:CapturedMemberBindings[0].ScriptName | Should -BeExactly $_
        $script:CapturedMemberBindings[0].Type | Should -BeExactly 'System.String'
        $script:CapturedMemberBindings[0].Value | Should -BeExactly 'member2.example.com'
        $script:CapturedMemberBindings[0].IsArray | Should -BeFalse
        $script:CapturedMemberBindings[0].IsObject | Should -BeFalse
    }

    It 'processes every configured FQDN sequentially as one scalar string: <Label>' -ForEach @(
        @{ Label = 'one configured Member'; Members = @('member1.example.com') }
        @{ Label = 'multiple configured Members'; Members = @('member1.example.com', 'member2.example.com') }
    ) {
        $script:CapturedMemberBindings = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $script:CapturedMemberBindings.Add([pscustomobject]@{
                    Value = $Parameters.GovernedTenantFqdn
                    Type  = $Parameters.GovernedTenantFqdn.GetType().FullName
                })
            return [pscustomobject]@{ Member = $Parameters.GovernedTenantFqdn; Status = 'Ready' }
        }

        $memberParameters = @{
            ScriptName     = 'Remove-GovernanceRelationshipCandidate.ps1'
            SelectedMember = $Members
            Parameters     = @{ GoverningTenantFqdn = 'master.example.com' }
        }
        $null = @(Invoke-GovernanceToolkitMemberScript @memberParameters)

        @($script:CapturedMemberBindings | ForEach-Object { $_.Value }) | Should -Be $Members
        @($script:CapturedMemberBindings | ForEach-Object { $_.Type }) |
            Should -Be @($Members | ForEach-Object { 'System.String' })
    }

    It 'retries a failed Member operation and then continues with the remaining configured Members' {
        $script:ProcessedMembers = [System.Collections.Generic.List[string]]::new()
        $script:MemberTwoAttempts = 0
        Mock Invoke-GovernanceToolkitScript {
            $memberName = $Parameters.GovernedTenantFqdn
            $script:ProcessedMembers.Add($memberName)

            if ($memberName -eq 'member2.example.com') {
                $script:MemberTwoAttempts++

                if ($script:MemberTwoAttempts -eq 1) {
                    throw 'Member sign-in failed'
                }
            }

            [pscustomobject]@{ Member = $memberName; Status = 'Ready'; Message = '' }
        }

        $ui = New-FakeHostUi -Answers @('R')
        $results = @(
            Invoke-GovernanceToolkitMemberScript -ScriptName 'Approve-GovernanceRelationshipRequest.ps1' -SelectedMember $script:StartupMembers -Parameters @{ GoverningTenantFqdn = 'master.example.com' } -SupportsStateChange -HostUi $ui
        )

        $script:ProcessedMembers | Should -Be @('member1.example.com', 'member2.example.com', 'member2.example.com', 'member3.example.com')
        $results.Count | Should -Be 3
        @($results | Where-Object Status -eq 'Ready').Count | Should -Be 3
        $ui.ReadCount | Should -Be 1
        Should -Invoke Invoke-GovernanceToolkitScript -Times 4 -Exactly
    }

    It 'returns a failed Member operation to the main menu on H without processing later Members' {
        $script:ProcessedMembers = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $memberName = $Parameters.GovernedTenantFqdn
            $script:ProcessedMembers.Add($memberName)

            if ($memberName -eq 'member2.example.com') {
                throw 'Member sign-in failed'
            }

            [pscustomobject]@{ Member = $memberName; Status = 'Ready'; Message = '' }
        }

        $ui = New-FakeHostUi -Answers @('H')
        try {
            $null = @(
                Invoke-GovernanceToolkitMemberScript -ScriptName 'Approve-GovernanceRelationshipRequest.ps1' -SelectedMember $script:StartupMembers -Parameters @{ GoverningTenantFqdn = 'master.example.com' } -SupportsStateChange -HostUi $ui
            )
        }
        catch {
            $caught = $_
        }

        $caught | Should -Not -BeNullOrEmpty
        $caught.Exception.Data['GovernanceToolkitReturnToMenu'] | Should -BeTrue
        $script:ProcessedMembers | Should -Be @('member1.example.com', 'member2.example.com')
    }
}

Describe 'Authentication dispatch and read-only vs state-changing operator scripts' {
    BeforeEach {
        Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue
        $tempRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('gov-toolkit-' + [guid]::NewGuid().ToString('N'))
        $engineFolder = Join-Path -Path $tempRoot -ChildPath 'AzureApiEngine'
        $null = New-Item -ItemType Directory -Path $engineFolder -Force
        foreach ($reqFile in $script:EngineRequiredFiles) {
            $null = New-Item -ItemType File -Path (Join-Path -Path $engineFolder -ChildPath $reqFile) -Force
        }

        $configFile = Join-Path -Path $tempRoot -ChildPath 'governanceRelationships.json'
        $configJson = @{
            governanceTenantPrimaryDomain = 'master.example.com'
            tenantGroupBank               = @(
                @{ tenantPrimaryDomain = 'member.example.com'; tenantId = $script:MemberId }
            )
            tenantGroupInhouse            = @()
            tenantGroupResource           = @()
        } | ConvertTo-Json -Depth 10
        [System.IO.File]::WriteAllText($configFile, $configJson, [System.Text.UTF8Encoding]::new($false))

        $nowUnix = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        $expUnix = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
        $masterJwt = New-ToolkitTestJwt -Claims @{
            tid  = $script:MasterId
            upn  = 'admin@master.example.com'
            scp  = ($script:MasterRequiredScopes -join ' ')
            wids = @($script:TgaRoleId)
            iat  = $nowUnix
            exp  = $expUnix
        }
        $memberDelegatedJwt = New-ToolkitTestJwt -Claims @{
            tid  = $script:MemberId
            idp  = "https://sts.windows.net/$($script:MasterId)/"
            upn  = 'admin@master.example.com'
            scp  = (($script:MemberRequiredScopes + $script:MemberOptionalScopes) -join ' ')
            wids = @($script:TgaRoleId, $script:RelAdminRoleId)
            iat  = $nowUnix
            exp  = $expUnix
        }

        $fakeEngine = New-FakeEngineWithTokens -TokensByTenant @{
            $script:MasterId = $masterJwt
            $script:MemberId = $memberDelegatedJwt
        }

        $global:ToolkitTest = [pscustomobject]@{
            TempRoot               = $tempRoot
            EngineFolder           = $engineFolder
            ConfigFile             = $configFile
            MasterId               = $script:MasterId
            MemberId               = $script:MemberId
            TgaRoleId              = $script:TgaRoleId
            RelAdminRoleId         = $script:RelAdminRoleId
            FakeEngine             = $fakeEngine
            ConnectedTenants       = [System.Collections.Generic.List[string]]::new()
            GraphCalls             = [System.Collections.Generic.List[object]]::new()
            CustomRelationships    = $null
            CustomInvitations      = $null
            CustomMasterRequests   = $null
            RelationshipTerminated = $false
            RelationshipCreated    = $false
            InvitationCreated      = $false
        }

        Mock Import-Module {}
        Mock New-AzureApiEngine { return $global:ToolkitTest.FakeEngine }
        Mock Start-AzureApiEngine {}
        Mock Stop-AzureApiEngine {}
        Mock Remove-AzureApiEngine {}
        Mock Resolve-AzureTenantId {
            if ($Tenant -eq 'master.example.com') { return $global:ToolkitTest.MasterId }
            if ($Tenant -eq 'member.example.com') { return $global:ToolkitTest.MemberId }
            return ''
        }
        Mock Connect-AzureApiEngine {
            $global:ToolkitTest.ConnectedTenants.Add([string] $TenantId)
            return [pscustomobject]@{ Connected = $true }
        }
        Mock Invoke-AzureApiRequest {
            $state = $global:ToolkitTest
            $state.GraphCalls.Add([pscustomobject]@{ TenantId = $TenantId; Method = $Method; Url = $Url; Body = $Body })

            if ($Url -like '*/me*') {
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ id = '00000000-0000-0000-0000-0000000000c3'; userPrincipalName = 'admin@master.example.com' } })
            }
            if ($Url -like '*roleAssignmentScheduleInstances*') {
                $roleInst = [pscustomobject]@{
                    id               = 'inst-1'
                    roleDefinitionId = $state.TgaRoleId
                    directoryScopeId = '/'
                    assignmentType   = 'Assigned'
                    roleDefinition   = [pscustomobject]@{ id = $state.TgaRoleId; displayName = 'Tenant Governance Administrator' }
                }
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = @($roleInst) } })
            }
            if ($Url -like '*/tenantGovernance/settings') {
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ canReceiveInvitations = $true } })
            }
            if ($Url -like '*/tenantGovernance/governancePolicyTemplates*') {
                $templates = @(
                    [pscustomobject]@{
                        id                                     = 'tpl-bnk-01'
                        displayName                            = 'Bnk-Tier1-01'
                        version                                = '2'
                        delegatedAdministrationRoleAssignments = @(
                            [pscustomobject]@{
                                groupDisplayName = 'GOV-Master-Bank'
                                roleTemplates    = @(
                                    [pscustomobject]@{ id = $state.TgaRoleId; name = 'Tenant Governance Administrator' }
                                    [pscustomobject]@{ id = $state.RelAdminRoleId; name = 'Tenant Governance Relationship Administrator' }
                                )
                            }
                        )
                        multiTenantApplicationsToProvision     = @()
                    }
                    [pscustomobject]@{
                        id                                     = 'default'
                        displayName                            = 'Default'
                        version                                = '1'
                        delegatedAdministrationRoleAssignments = @()
                        multiTenantApplicationsToProvision     = @()
                    }
                )
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = $templates } })
            }
            if ($Method -eq 'GET' -and $Url -like '*/tenantGovernance/governanceRelationships*') {
                if ($null -ne $state.CustomRelationships) {
                    $customRelationships = [System.Collections.Generic.List[object]]::new()

                    foreach ($relationship in @($state.CustomRelationships)) {
                        $customRelationships.Add($relationship)
                    }

                    if ($state.RelationshipCreated) {
                        $customRelationships.Add([pscustomobject]@{
                                id                 = 'relcurrent-0000-0000-0000-000000000001'
                                governingTenantId  = $state.MasterId
                                governedTenantId   = $state.MemberId
                                governedTenantName = 'Member Bank'
                                status             = 'active'
                                createdType        = 'approvedByAdmin'
                                policySnapshot     = [pscustomobject]@{
                                    policyId                               = 'tpl-bnk-01'
                                    version                                = '2'
                                    delegatedAdministrationRoleAssignments = @()
                                    multiTenantApplicationsToProvision     = @()
                                }
                            })
                    }

                    return @([pscustomobject]@{
                            Success    = $true
                            StatusCode = 200
                            Body       = [pscustomobject]@{ value = $customRelationships.ToArray() }
                        })
                }

                $rels = [System.Collections.Generic.List[object]]::new()
                if (-not $state.RelationshipTerminated) {
                    $rels.Add([pscustomobject]@{
                            id                 = 'orphan99-0000-0000-0000-000000000099'
                            governingTenantId  = $state.MasterId
                            governedTenantId   = $state.MemberId
                            governedTenantName = 'Member Bank'
                            status             = 'active'
                            createdType        = 'approvedByAdmin'
                            creationDateTime   = '2026-01-15T10:00:00Z'
                            policySnapshot     = [pscustomobject]@{
                                policyId                               = 'deleted-template-id'
                                version                                = '1'
                                delegatedAdministrationRoleAssignments = @(
                                    [pscustomobject]@{
                                        roleTemplates = @([pscustomobject]@{ id = '00000000-0000-0000-0000-0000000000e9'; name = 'Helpdesk Administrator' })
                                    }
                                )
                                multiTenantApplicationsToProvision     = @()
                            }
                        })
                }
                if ($state.RelationshipCreated) {
                    $rels.Add([pscustomobject]@{
                            id                 = 'relcurrent-0000-0000-0000-000000000001'
                            governingTenantId  = $state.MasterId
                            governedTenantId   = $state.MemberId
                            governedTenantName = 'Member Bank'
                            status             = 'active'
                            createdType        = 'approvedByAdmin'
                            policySnapshot     = [pscustomobject]@{
                                policyId                               = 'tpl-bnk-01'
                                version                                = '2'
                                delegatedAdministrationRoleAssignments = @(
                                    [pscustomobject]@{
                                        roleTemplates = @(
                                            [pscustomobject]@{ id = $state.TgaRoleId; name = 'Tenant Governance Administrator' }
                                            [pscustomobject]@{ id = $state.RelAdminRoleId; name = 'Tenant Governance Relationship Administrator' }
                                        )
                                    }
                                )
                                multiTenantApplicationsToProvision     = @()
                            }
                        })
                }
                else {
                    $rels.Add([pscustomobject]@{
                            id                 = 'relcarrier-0000-0000-0000-000000000002'
                            governingTenantId  = $state.MasterId
                            governedTenantId   = $state.MemberId
                            governedTenantName = 'Member Bank'
                            status             = 'active'
                            createdType        = 'addOnTenant'
                            policySnapshot     = [pscustomobject]@{
                                policyId                               = 'other-carrier'
                                version                                = '1'
                                delegatedAdministrationRoleAssignments = @(
                                    [pscustomobject]@{
                                        roleTemplates = @(
                                            [pscustomobject]@{ id = $state.TgaRoleId; name = 'Tenant Governance Administrator' }
                                            [pscustomobject]@{ id = $state.RelAdminRoleId; name = 'Tenant Governance Relationship Administrator' }
                                        )
                                    }
                                )
                                multiTenantApplicationsToProvision     = @()
                            }
                        })
                }
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = $rels.ToArray() } })
            }
            if ($Method -eq 'GET' -and $Url -like '*/tenantGovernance/governanceInvitations*') {
                $invitations = if ($null -ne $state.CustomInvitations) {
                    @($state.CustomInvitations)
                }
                elseif ($state.InvitationCreated) {
                    @(
                        [pscustomobject]@{
                            id                    = 'invitation-initial-01'
                            governingTenantId     = $state.MasterId
                            governedTenantId      = $state.MemberId
                            governingTenantName   = 'Master'
                            governedTenantName    = 'Member Bank'
                            createdDateTime       = [DateTime]::UtcNow.AddMinutes(-1).ToString('o')
                            expirationDateTime    = [DateTime]::UtcNow.AddDays(1).ToString('o')
                        }
                    )
                }
                else {
                    @()
                }

                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = $invitations } })
            }
            if ($Method -eq 'GET' -and $Url -like '*/tenantGovernance/governanceRequests*') {
                $reqs = if ($null -ne $state.CustomMasterRequests) {
                    @($state.CustomMasterRequests)
                }
                elseif ($TenantId -eq $state.MemberId) {
                    @(
                        [pscustomobject]@{
                            id                 = 'req-open-01'
                            governingTenantId  = $state.MasterId
                            governedTenantId   = $state.MemberId
                            status             = 'pending'
                            expirationDateTime = [DateTime]::UtcNow.AddDays(5).ToString('o')
                            policySnapshot     = [pscustomobject]@{
                                policyId                               = 'tpl-bnk-01'
                                version                                = '2'
                                delegatedAdministrationRoleAssignments = @()
                                multiTenantApplicationsToProvision     = @()
                            }
                        }
                    )
                }
                else {
                    @()
                }
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = $reqs } })
            }
            if ($Method -eq 'POST' -and $Url -like '*/tenantGovernance/governanceInvitations') {
                $state.InvitationCreated = $true
                return @([pscustomobject]@{
                        Success    = $true
                        StatusCode = 201
                        Body       = [pscustomobject]@{
                            id                    = 'invitation-initial-01'
                            governingTenantId     = $state.MasterId
                            governedTenantId      = $state.MemberId
                            governingTenantName   = 'Master'
                            governedTenantName    = 'Member Bank'
                            createdDateTime       = [DateTime]::UtcNow.ToString('o')
                            expirationDateTime    = [DateTime]::UtcNow.AddDays(1).ToString('o')
                        }
                    })
            }
            if ($Method -eq 'POST' -and $Url -like '*/tenantGovernance/governanceRequests') {
                return @([pscustomobject]@{
                        Success    = $true
                        StatusCode = 201
                        Body       = [pscustomobject]@{
                            id                = 'req-open-01'
                            governingTenantId = $state.MasterId
                            governedTenantId  = $state.MemberId
                            status            = 'pending'
                            policySnapshot    = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
                        }
                    })
            }
            if ($Method -eq 'PATCH' -and $Url -like '*/tenantGovernance/governanceRequests/*') {
                $state.RelationshipCreated = $true
                return @([pscustomobject]@{ Success = $true; StatusCode = 204; Body = $null })
            }
            if ($Method -eq 'PATCH' -and $Url -like '*/tenantGovernance/governanceRelationships/*') {
                $state.RelationshipTerminated = $true
                return @([pscustomobject]@{ Success = $true; StatusCode = 204; Body = $null })
            }

            throw "Unexpected Graph call in test: $Method $Url"
        }
    }

    AfterEach {
        if ($null -ne $global:ToolkitTest -and $global:ToolkitTest.TempRoot) {
            Remove-Item -LiteralPath $global:ToolkitTest.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'runs Get-GovernanceTemplate.ps1 read-only against Master001 only and returns the template schema' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceTemplate.ps1'
        Mock Show-GovernanceOperationCompletion {}
        $output = & $scriptPath -GoverningTenantFqdn 'master.example.com' -Prefix 'Bnk' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $templates = @($output)

        $templates.Count | Should -Be 1
        $templates[0].Id | Should -BeExactly 'tpl-bnk-01'
        $templates[0].DisplayName | Should -BeExactly 'Bnk-Tier1-01'
        $templates[0].Version | Should -Be 2
        $templates[0].RoleCount | Should -Be 1
        @($templates[0].delegatedAdministrationRoleAssignments).Count | Should -Be 1
        @($templates[0].delegatedAdministrationRoleAssignments[0].roleTemplates).Count | Should -Be 2
        $templates[0].delegatedAdministrationRoleAssignments[0].roleTemplates.name |
            Should -Be @('Tenant Governance Administrator', 'Tenant Governance Relationship Administrator')
        @($templates[0].multiTenantApplicationsToProvision).Count | Should -Be 0
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'runs Get-GovernanceRelationship.ps1 read-only for all relationships [3] and for a specified Member [4]' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        Mock Show-GovernanceOperationCompletion {}

        $all = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)
        $filtered = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)

        $all.Count | Should -Be 2
        $filtered.Count | Should -Be 2
        @($all | ForEach-Object { $_.status }) | Should -Be @('active', 'active')
        @($filtered | Where-Object { $_.governedTenantId -ne $global:ToolkitTest.MemberId }).Count | Should -Be 0
        @($global:ToolkitTest.ConnectedTenants | Select-Object -Unique) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'filters direct relationship output by <Filter> and preserves the Graph objects' -ForEach @(
        @{ Filter = 'Active'; Expected = @('active') }
        @{ Filter = 'Terminated'; Expected = @('terminated') }
        @{ Filter = 'All'; Expected = @('active', 'terminated', 'futureStatus') }
    ) {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                = 'rel-active'
                governingTenantId = $global:ToolkitTest.MasterId
                governedTenantId  = $global:ToolkitTest.MemberId
                status            = 'active'
                policySnapshot    = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
            [pscustomobject]@{
                id                = 'rel-terminated'
                governingTenantId = $global:ToolkitTest.MasterId
                governedTenantId  = $global:ToolkitTest.MemberId
                status            = 'terminated'
                policySnapshot    = [pscustomobject]@{ policyId = 'tpl-deleted'; version = '1' }
            }
            [pscustomobject]@{
                id                = 'rel-future'
                governingTenantId = $global:ToolkitTest.MasterId
                governedTenantId  = $global:ToolkitTest.MemberId
                status            = 'futureStatus'
                policySnapshot    = [pscustomobject]@{ policyId = 'tpl-future'; version = '1' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'

        $output = @(
            & $scriptPath -GoverningTenantFqdn 'master.example.com' -RelationshipStatus $Filter -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        @($output | ForEach-Object { $_.status }) | Should -Be $Expected
        @($output | Where-Object { $null -eq $_.PSObject.Properties['status'] }).Count | Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceRequests*' }).Count |
            Should -Be 0
    }

    It 'filters one Member by the resolved governedTenantId and not by a display name' {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-member'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                governedTenantName = 'Member002'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
            [pscustomobject]@{
                id                 = 'rel-same-name-other-tenant'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = '00000000-0000-0000-0000-0000000000d4'
                governedTenantName = 'Member002'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'

        $relationshipParameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            RelationshipStatus  = 'Active'
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }
        $output = @(& $scriptPath @relationshipParameters 6>$null)

        $output.id | Should -Be @('rel-member')
        $output.governedTenantId | Should -Be @($global:ToolkitTest.MemberId)
    }

    It 'rejects an unknown configured Member FQDN before relationship discovery' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'

        {
            $relationshipParameters = @{
                GoverningTenantFqdn = 'master.example.com'
                GovernedTenantFqdn  = 'unknown.example.com'
                ConfigurationPath   = $global:ToolkitTest.ConfigFile
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            & $scriptPath @relationshipParameters 6>$null
        } | Should -Throw -ExpectedMessage '*steht nicht in der Konfiguration*'
        @($global:ToolkitTest.GraphCalls).Count | Should -Be 0
    }

    It 'returns no structured relationships when the selected filter has zero matches' {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-active'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'

        $output = @(
            & $scriptPath -GoverningTenantFqdn 'master.example.com' -RelationshipStatus 'Terminated' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $output.Count | Should -Be 0
    }

    It 'runs Compare-GovernanceRelationship.ps1 read-only in Master001 and classifies Missing and Orphan accurately' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Compare-GovernanceRelationship.ps1'
        Mock Show-GovernanceOperationCompletion {}
        $results = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)

        $results.Count | Should -Be 1
        $results[0].Member | Should -BeExactly 'member.example.com'
        $results[0].Prefix | Should -BeExactly 'Bnk'
        @($results[0].Reconciliation.Missing).Count | Should -Be 1
        @($results[0].Reconciliation.Orphan).Count | Should -Be 1
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'runs Find-GovernanceRelationshipCandidate.ps1 read-only without prompting and returns Orphan candidates only' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceRelationshipCandidate.ps1'
        Mock Read-TerminationAnswer { throw 'Must not prompt during candidate discovery' }

        $candidates = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)

        $candidates.Count | Should -Be 1
        $candidates[0].Id | Should -BeExactly 'orphan99-0000-0000-0000-000000000099'
        $candidates[0].Kind | Should -BeExactly 'Orphan'
        $candidates[0].Member | Should -BeExactly 'member.example.com'
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
    }

    It 'creates requests in Master001 via New-GovernanceRelationshipRequest.ps1 and sends nothing under -WhatIf' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'New-GovernanceRelationshipRequest.ps1'
        Mock Show-GovernanceOperationCompletion {}

        $whatIfResult = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -WhatIf 6>$null)
        $whatIfResult[0].Status | Should -BeExactly 'Planned'
        $whatIfResult[0].RequestsRequired | Should -Be 1
        $whatIfResult[0].RequestsCreated | Should -Be 0
        $whatIfResult[0].RequestsFailed | Should -Be 0
        $whatIfResult[0].RequestsStillPending | Should -Be 0
        $whatIfResult[0].ProcessingFailed | Should -BeFalse
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty

        $liveResult = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null)
        $liveResult[0].Status | Should -BeExactly 'Pending'
        @($liveResult[0].Sent).Count | Should -Be 1
        $liveResult[0].Missing | Should -Be 1
        $liveResult[0].Stale | Should -Be 0
        $liveResult[0].ExistingPending | Should -Be 0
        $liveResult[0].RequestsRequired | Should -Be 1
        $liveResult[0].RequestsCreated | Should -Be 1
        $liveResult[0].RequestsFailed | Should -Be 0
        $liveResult[0].RequestsStillPending | Should -Be 1
        $liveResult[0].ProcessingFailed | Should -BeFalse
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -eq 'POST' }).Count | Should -Be 1
        @($global:ToolkitTest.ConnectedTenants | Select-Object -Unique) | Should -Be @($global:ToolkitTest.MasterId)
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'reports an existing option 6 PendingRequest as Pending without recreating it' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'New-GovernanceRelationshipRequest.ps1'
        Mock Invoke-GovernanceRelationshipComparison {
            [pscustomobject]@{
                Member          = 'member.example.com'
                MemberTenantId  = $global:ToolkitTest.MemberId
                Mode            = 'reconciliation'
                Reconciliation  = [pscustomobject]@{
                    Work           = @()
                    Missing        = @()
                    Stale          = @()
                    Current        = @()
                    PendingRequest = @(
                        [pscustomobject]@{
                            Template = [pscustomobject]@{ Id = 'tpl-bnk-01'; DisplayName = 'Bnk-Tier1-01'; Version = 2 }
                            Request  = [pscustomobject]@{ Id = 'req-existing'; PolicyId = 'tpl-bnk-01'; Status = 'pending' }
                            Kind     = 'Missing'
                        }
                    )
                    Orphan         = @()
                    Empty          = @()
                    OtherGroup     = @()
                    EmptyTemplate  = @()
                }
                Error = ''
            }
        }

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'Pending'
        $result.ExistingPending | Should -Be 1
        $result.RequestsRequired | Should -Be 0
        $result.RequestsCreated | Should -Be 0
        $result.RequestsStillPending | Should -Be 1
        $result.ProcessingFailed | Should -BeFalse
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        @($global:ToolkitTest.ConnectedTenants | Select-Object -Unique) | Should -Be @($global:ToolkitTest.MasterId)
    }

    It 'authenticates to Master001 and Member in Approve-GovernanceRelationshipRequest.ps1, accepts pending requests and verifies active relationships' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Approve-GovernanceRelationshipRequest.ps1'
        Mock Show-GovernanceOperationCompletion {}

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'Ready'
        @($result.Verified).Count | Should -Be 1
        $result.RequestsFound | Should -Be 1
        $result.RequestsAccepted | Should -Be 1
        $result.RequestsSkipped | Should -Be 0
        $result.RequestAcceptanceFailed | Should -Be 0
        $result.RelationshipsVerified | Should -Be 1
        $result.RelationshipVerificationFailed | Should -Be 0
        $result.RequestsStillPending | Should -Be 0
        $result.ProcessingFailed | Should -BeFalse
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId, $global:ToolkitTest.MemberId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -eq 'PATCH' -and $_.TenantId -eq $global:ToolkitTest.MemberId }).Count | Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.TenantId -eq $global:ToolkitTest.MemberId -and
                $_.Method -eq 'GET' -and
                $_.Url -like '*/governanceRequests*'
            }).Count | Should -BeGreaterThan 0
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.TenantId -eq $global:ToolkitTest.MemberId -and
                $_.Url -match 'governanceInvitations|governanceRelationships'
            }).Count | Should -Be 0
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'records one skipped request without treating the operator decision as an acceptance failure' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Approve-GovernanceRelationshipRequest.ps1'
        Mock Approve-GovernanceRequest { 'Declined' }
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            EngineModulePath    = $global:ToolkitTest.EngineFolder
            Confirm             = $false
        }

        $result = & $scriptPath @parameters 6>$null

        $result.Status | Should -BeExactly 'Pending'
        $result.RequestsFound | Should -Be 1
        $result.RequestsAccepted | Should -Be 0
        $result.RequestsSkipped | Should -Be 1
        $result.RequestAcceptanceFailed | Should -Be 0
        $result.RelationshipsVerified | Should -Be 0
        $result.RelationshipVerificationFailed | Should -Be 0
        $result.RequestsStillPending | Should -Be 1
        $result.ProcessingFailed | Should -BeFalse
    }

    It 'records a request acceptance failure and keeps the request pending' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Approve-GovernanceRelationshipRequest.ps1'
        Mock Approve-GovernanceRequest {
            throw 'Annahme fehlgeschlagen'
        }
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            EngineModulePath    = $global:ToolkitTest.EngineFolder
            Confirm             = $false
        }

        $result = & $scriptPath @parameters 6>$null

        $result.Status | Should -BeExactly 'Failed'
        $result.RequestsFound | Should -Be 1
        $result.RequestsAccepted | Should -Be 0
        $result.RequestsSkipped | Should -Be 0
        $result.RequestAcceptanceFailed | Should -Be 1
        $result.RequestsStillPending | Should -Be 1
        $result.ProcessingFailed | Should -BeTrue
    }

    It 'records an accepted request whose relationship verification fails without calling it still pending' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Approve-GovernanceRelationshipRequest.ps1'
        Mock Confirm-AcceptedRelationship {
            return [pscustomobject]@{
                Verified   = @()
                Unverified = @($Accepted)
            }
        }
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            EngineModulePath    = $global:ToolkitTest.EngineFolder
            Confirm             = $false
        }

        $result = & $scriptPath @parameters 6>$null

        $result.RequestsFound | Should -Be 1
        $result.RequestsAccepted | Should -Be 1
        $result.RelationshipsVerified | Should -Be 0
        $result.RelationshipVerificationFailed | Should -Be 1
        $result.RequestsStillPending | Should -Be 0
        $result.ProcessingFailed | Should -BeTrue
    }

    It 'records a zero-request acceptance result without inventing pending requests' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Approve-GovernanceRelationshipRequest.ps1'
        Mock Get-GovernanceRequest {
            if ($Kind -eq 'Member') { return @() }
            return @()
        }
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        $result = & $scriptPath @parameters 6>$null

        $result.RequestsFound | Should -Be 0
        $result.RequestsAccepted | Should -Be 0
        $result.RequestsSkipped | Should -Be 0
        $result.RequestAcceptanceFailed | Should -Be 0
        $result.RelationshipsVerified | Should -Be 0
        $result.RelationshipVerificationFailed | Should -Be 0
        $result.RequestsStillPending | Should -Be 0
        $result.ProcessingFailed | Should -BeFalse
    }

    It 'returns a successful zero-termination result when no Orphan or Empty candidate exists' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationshipCandidate.ps1'
        Mock Get-TerminationCandidate {}
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            RelationshipId      = @('not-classified-0000-0000-0000-000000000000')
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        $result = & $scriptPath @parameters 6>$null

        $result.Status | Should -BeExactly 'Ready'
        $result.Terminated | Should -Be 0
        @($result.Failed).Count | Should -Be 0
        $result.Skipped | Should -Be 0
        $result.Declined | Should -Be 0
        $result.Message | Should -Match 'Keine verwaisten \(Orphan\) oder leeren \(Empty\) Beziehungen'
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
    }

    It 'processes discovered candidates without prompting for a relationship ID' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationshipCandidate.ps1'
        $global:OperatorInputParameters = [System.Collections.Generic.List[string]]::new()
        Mock Get-TerminationPromptMode { return 'Ask' }
        Mock Read-GovernanceOperatorInput {
            $global:OperatorInputParameters.Add([string] $ParameterName)
            return [string] $CurrentValue
        }
        Mock Read-TerminationAnswer { return 'orphan99' }
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            GovernedTenantFqdn  = 'member.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        $result = & $scriptPath @parameters 6>$null

        $result.Terminated | Should -Be 1
        $result.Declined | Should -Be 0
        $global:OperatorInputParameters | Should -Not -Contain 'RelationshipId'
        Should -Invoke Read-TerminationAnswer -Times 1 -Exactly
    }

    It 'requires 8-character typed confirmation per relationship in Remove-GovernanceRelationshipCandidate.ps1 and terminates nothing with -Confirm:$false or non-eligible IDs' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationshipCandidate.ps1'

        $confirmOffResult = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('orphan99-0000-0000-0000-000000000099') -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null
        $confirmOffResult.Terminated | Should -Be 0
        $global:ToolkitTest.RelationshipTerminated | Should -BeFalse
        $confirmOffResult.PSObject.Properties.Name |
            Should -Be @('Member', 'Status', 'Terminated', 'Failed', 'Skipped', 'Declined', 'Message')

        Mock Get-TerminationPromptMode { return 'Ask' }
        Mock Read-TerminationAnswer { return 'orphan99' }

        $nonEligibleResult = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('relcarrier-0000-0000-0000-000000000002') -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $nonEligibleResult.Terminated | Should -Be 0
        $nonEligibleResult.Skipped | Should -Be 1
        $global:ToolkitTest.RelationshipTerminated | Should -BeFalse

        $terminatedResult = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('orphan99-0000-0000-0000-000000000099') -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $terminatedResult.Status | Should -BeExactly 'Ready'
        $terminatedResult.Terminated | Should -Be 1
        $global:ToolkitTest.RelationshipTerminated | Should -BeTrue
        Should -Invoke Read-TerminationAnswer -Times 1 -Exactly
        (Get-Command -Name $scriptPath).Parameters['GovernedTenantFqdn'].ParameterType |
            Should -Be ([string])
    }

    It 'requires individual 8-character confirmation for each relationship when multiple candidates exist' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationshipCandidate.ps1'
        $answers = [System.Collections.Generic.Queue[string]]::new()
        $answers.Enqueue('wrong-id')
        $global:ToolkitTest | Add-Member -NotePropertyName AnswerQueue -NotePropertyValue $answers -Force

        Mock Get-TerminationPromptMode { return 'Ask' }
        Mock Read-TerminationAnswer { return $global:ToolkitTest.AnswerQueue.Dequeue() }

        $declinedOutcome = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('orphan99-0000-0000-0000-000000000099') -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $declinedOutcome.Terminated | Should -Be 0
        $declinedOutcome.Declined | Should -Be 1
        $declinedOutcome.Status | Should -BeExactly 'Ready'
        $global:ToolkitTest.RelationshipTerminated | Should -BeFalse
        Should -Invoke Read-TerminationAnswer -Times 1 -Exactly
    }

    It 'rejects missing mandatory parameters in non-interactive mode and rejects invalid -Action values' {
        Mock Test-InteractiveHost { return $false }

        { Read-GovernanceOperatorInput -Prompt 'Master' -ParameterName 'GoverningTenantFqdn' -CurrentValue '' } |
            Should -Throw -ExpectedMessage '*-GoverningTenantFqdn*'

        { & $script:LauncherPath -Action '99' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null } |
            Should -Throw -ExpectedMessage '*Ungültiger Wert für -Action*'
    }

    It 'runs Invoke-GovernanceRelationship.ps1 end-to-end and preserves the full New-MemberResult schema' {
        (Get-GovernanceToolkitSessionContext -GoverningTenantFqdn 'master.example.com') | Should -BeNullOrEmpty
        $results = @(& $script:EndToEndPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null)

        $results.Count | Should -Be 1
        $results[0].Member | Should -BeExactly 'member.example.com'
        $results[0].Status | Should -BeExactly 'Ready'
        $results[0].Created | Should -Be 1
        $results[0].Orphans | Should -Be 1
        $results[0].Terminated | Should -Be 0
        $results[0].RoleUsed | Should -BeExactly 'Tenant Governance Administrator (Delegation)'
    }

    It 'reuses the already authenticated startup Master context for end-to-end reconciliation and authenticates each Member only on demand' {
        $startupOptions = @{
            EngineModulePath            = $global:ToolkitTest.EngineFolder
            RoleActivationJustification = 'Toolkit startup test'
            RoleActivationTicketNumber  = ''
            RoleActivationTicketSystem  = ''
            RenewExpiringRole           = $true
            TimeoutMinutes              = 10
            LogPath                     = ''
            Diagnostic                  = $false
        }
        $sessionContext = Initialize-GovernanceToolkitContext -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RoleActivationDurationHours 2 -CommonOptions $startupOptions
        $global:GovernanceToolkitSessionContext = $sessionContext

        try {
            $results = @(
                & $script:EndToEndPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -RoleActivationDurationMinutes 120 -Confirm:$false 6>$null
            )

            $results.Count | Should -Be 1
            $results[0].Status | Should -BeExactly 'Ready'
            @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId, $global:ToolkitTest.MemberId)
            Should -Invoke New-AzureApiEngine -Times 1 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 2 -Exactly
            Should -Invoke Stop-AzureApiEngine -Times 0 -Exactly
        }
        finally {
            Stop-GovernanceToolkitContext -SessionContext $sessionContext
        }
    }

    It 'invokes the captured Console duration reader through the real launcher provider' {
        $startupOptions = @{
            EngineModulePath            = $global:ToolkitTest.EngineFolder
            RoleActivationJustification = 'Toolkit startup test'
            RoleActivationTicketNumber  = ''
            RoleActivationTicketSystem  = ''
            RenewExpiringRole           = $true
            TimeoutMinutes              = 10
            LogPath                     = ''
            Diagnostic                  = $false
        }
        $ui = New-FakeHostUi -Answers @('3')
        $sessionContext = Initialize-GovernanceToolkitContext -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -CommonOptions $startupOptions -HostUi $ui

        try {
            $minutes = & $sessionContext.RoleActivationDurationProvider $sessionContext.MasterSession $null

            $minutes | Should -Be 180
            $ui.ReadCount | Should -Be 1
            $sessionContext.RoleActivationDurationHours | Should -BeNullOrEmpty
            $sessionContext.RoleActivationDurationMinutes | Should -BeNullOrEmpty
        }
        finally {
            Stop-GovernanceToolkitContext -SessionContext $sessionContext
        }
    }

    It 'bypasses the Console reader for an explicitly supplied duration and validates it only in the provider' {
        Mock Read-GovernanceToolkitPimDurationHours { throw 'the console reader must not run for a supplied duration' }
        $startupOptions = @{
            EngineModulePath            = $global:ToolkitTest.EngineFolder
            RoleActivationJustification = 'Toolkit startup test'
            RoleActivationTicketNumber  = ''
            RoleActivationTicketSystem  = ''
            RenewExpiringRole           = $true
            TimeoutMinutes              = 10
            LogPath                     = ''
            Diagnostic                  = $false
        }
        $sessionContext = Initialize-GovernanceToolkitContext -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RoleActivationDurationHours 4 -DurationWasSupplied -CommonOptions $startupOptions

        try {
            $minutes = & $sessionContext.RoleActivationDurationProvider $sessionContext.MasterSession $null

            $minutes | Should -Be 240
            Should -Invoke Read-GovernanceToolkitPimDurationHours -Times 0 -Exactly
        }
        finally {
            Stop-GovernanceToolkitContext -SessionContext $sessionContext
        }
    }

    It 'defers invalid supplied duration validation until the real provider is required' {
        $startupOptions = @{
            EngineModulePath            = $global:ToolkitTest.EngineFolder
            RoleActivationJustification = 'Toolkit startup test'
            RoleActivationTicketNumber  = ''
            RoleActivationTicketSystem  = ''
            RenewExpiringRole           = $true
            TimeoutMinutes              = 10
            LogPath                     = ''
            Diagnostic                  = $false
        }
        $sessionContext = Initialize-GovernanceToolkitContext -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RoleActivationDurationHours 9 -DurationWasSupplied -CommonOptions $startupOptions

        try {
            {
                & $sessionContext.RoleActivationDurationProvider $sessionContext.MasterSession $null
            } | Should -Throw -ExpectedMessage "*Ungültige PIM-Aktivierungsdauer*"
        }
        finally {
            Stop-GovernanceToolkitContext -SessionContext $sessionContext
        }
    }

    It 'invokes Start-GovernanceToolkit.ps1 non-interactively via -Action 2 and returns the discovered templates' {
        Mock Show-GovernanceOperationCompletion {}
        $templates = @(
            & $script:LauncherPath -Action '2' -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RoleActivationDurationHours 2 -Prefix 'Bnk' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $templates.Count | Should -Be 1
        $templates[0].DisplayName | Should -BeExactly 'Bnk-Tier1-01'
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        Should -Invoke Connect-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'routes Start-GovernanceToolkit.ps1 -Action 1 to onboarding discovery and preserves no-change semantics' {
        Mock Show-GovernanceOperationCompletion {}
        $results = @(
            & $script:LauncherPath -Action '1' -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RoleActivationDurationHours 2 -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $results.Count | Should -Be 1
        $results[0].Status | Should -BeExactly 'AlreadyOnboarded'
        $results[0].Error | Should -BeNullOrEmpty
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        Should -Invoke Connect-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
    }

    It 'discovers an active Member as AlreadyOnboarded without Member authentication or mutation' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'
        $candidate = @(
            & $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $candidate.Count | Should -Be 1
        $candidate[0].Status | Should -BeExactly 'AlreadyOnboarded'
        $candidate[0].ActiveRelationshipCount | Should -Be 2
        $candidate[0].MemberTenantId | Should -BeExactly $global:ToolkitTest.MemberId
        $candidate[0].Error | Should -BeNullOrEmpty
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governancePolicyTemplates*' }) |
            Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceRequests*' }) |
            Should -BeNullOrEmpty
    }

    It 'matches onboarding relationships by governedTenantId and not by duplicate display name' {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-same-name-other-tenant'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = '00000000-0000-0000-0000-0000000000f4'
                governedTenantName = 'Member Bank'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'

        $candidate = & $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null

        $candidate.Status | Should -BeExactly 'NotOnboarded'
        $candidate.ActiveRelationshipCount | Should -Be 0
        $candidate.MemberTenantId | Should -BeExactly $global:ToolkitTest.MemberId
    }

    It 'classifies a valid invitation without active relationships as PendingOnboarding' {
        $global:ToolkitTest.CustomRelationships = @()
        $global:ToolkitTest.CustomInvitations = @(
            [pscustomobject]@{
                id                    = 'invite-valid'
                governingTenantId     = $global:ToolkitTest.MasterId
                governedTenantId      = $global:ToolkitTest.MemberId
                governedTenantName    = 'Member Bank'
                createdDateTime       = [DateTime]::UtcNow.AddMinutes(-5).ToString('o')
                expirationDateTime    = [DateTime]::UtcNow.AddHours(2).ToString('o')
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'

        $candidate = & $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null

        $candidate.Status | Should -BeExactly 'PendingOnboarding'
        $candidate.InvitationId | Should -BeExactly 'invite-valid'
        $candidate.InvitationStatus | Should -BeExactly 'Valid'
        $candidate.ActiveRelationshipCount | Should -Be 0
    }

    It 'classifies a pending initial request without an invitation as PendingOnboarding' {
        $global:ToolkitTest.CustomRelationships = @()
        $global:ToolkitTest.CustomMasterRequests = @(
            [pscustomobject]@{
                id                 = 'request-pending-initial'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                status             = 'pending'
                expirationDateTime = [DateTime]::UtcNow.AddDays(2).ToString('o')
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'

        $candidate = & $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null

        $candidate.Status | Should -BeExactly 'PendingOnboarding'
        $candidate.PendingInitialRequestCount | Should -Be 1
        $candidate.InvitationStatus | Should -BeExactly 'None'
    }

    It 'returns a structured ResolutionFailed candidate for an unknown configured selection before Graph authentication' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'

        {
            & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'unknown.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        } | Should -Throw -ExpectedMessage '*steht nicht in der Konfiguration*'
        @($global:ToolkitTest.ConnectedTenants).Count | Should -Be 0
    }

    It 'returns ResolutionFailed for a configured Member whose canonical tenant ID cannot be resolved' {
        Mock Resolve-AzureTenantId {
            if ($Tenant -eq 'master.example.com') {
                return $global:ToolkitTest.MasterId
            }

            return ''
        }
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Find-GovernanceTenantOnboardingCandidate.ps1'

        $candidate = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null

        $candidate.Status | Should -BeExactly 'ResolutionFailed'
        $candidate.MemberTenantId | Should -BeNullOrEmpty
        $candidate.Error | Should -Match 'konnte nicht ermittelt'
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceRelationships*' }).Count |
            Should -Be 0
    }

    It 'creates only genuinely absent initial requests when onboarding needs multiple templates' {
        $masterSession = [pscustomobject]@{
            Engine     = $global:ToolkitTest.FakeEngine
            Kind       = 'Master'
            TenantFqdn = 'master.example.com'
            TenantId   = $global:ToolkitTest.MasterId
        }
        $templates = @(
            [pscustomobject]@{ Id = 'tpl-1'; DisplayName = 'Bnk-Tier1-01'; Version = 1 }
            [pscustomobject]@{ Id = 'tpl-2'; DisplayName = 'Bnk-Tier1-02'; Version = 1 }
        )
        $existing = @(
            [pscustomobject]@{
                Id       = 'request-existing-1'
                PolicyId = 'tpl-1'
                Status   = 'pending'
            }
        )
        $script:InitialRequestWork = $null
        Mock Invoke-RequestCreation {
            $script:InitialRequestWork = @($Work)
            return [pscustomobject]@{
                Sent = @(
                    [pscustomobject]@{
                        Template  = $templates[1]
                        Kind      = 'Initial'
                        RequestId = 'request-new-2'
                        Request   = [pscustomobject]@{ Id = 'request-new-2'; PolicyId = 'tpl-2'; Status = 'pending' }
                    }
                )
                Current     = 0
                FailedCount = 0
                Problems    = @()
            }
        }

        $requestPlan = Use-GovernanceSession -Session $masterSession -ScriptBlock {
            New-GovernanceInitialRequest -RequiredTemplate $templates -ExistingPendingRequest $existing -MasterTenantId $global:ToolkitTest.MasterId -MemberTenantId $global:ToolkitTest.MemberId -MemberFqdn 'member.example.com'
        }

        $requestPlan.InitialRequestsFound | Should -Be 1
        $requestPlan.Created | Should -Be 1
        @($requestPlan.Sent).Count | Should -Be 2
        @($script:InitialRequestWork).Count | Should -Be 1
        $script:InitialRequestWork[0].Template.Id | Should -BeExactly 'tpl-2'
        $script:InitialRequestWork[0].Kind | Should -BeExactly 'Initial'
    }

    It 'requires a valid invitation when pending requests cover only part of a multi-template onboarding' {
        $masterSession = [pscustomobject]@{
            Engine       = $global:ToolkitTest.FakeEngine
            Kind         = 'Master'
            TenantFqdn   = 'master.example.com'
            TenantId     = $global:ToolkitTest.MasterId
            RoleEndUtc   = [DateTime]::UtcNow.AddHours(1)
            Account      = 'admin@master.example.com'
        }
        $templates = @(
            [pscustomobject]@{ Id = 'tpl-1'; DisplayName = 'Bnk-Tier1-01'; Version = 1 }
            [pscustomobject]@{ Id = 'tpl-2'; DisplayName = 'Bnk-Tier1-02'; Version = 1 }
        )
        $existingRequest = [pscustomobject]@{
            Id       = 'request-existing-1'
            PolicyId = 'tpl-1'
            Status   = 'pending'
        }
        $candidate = New-GovernanceOnboardingCandidate -MemberName 'Member Bank' -MemberTenantFqdn 'member.example.com' -MemberTenantId $global:ToolkitTest.MemberId -Status 'PendingOnboarding' -PendingInitialRequestCount 1
        $plan = [pscustomobject]@{
            Candidate       = $candidate
            Templates       = $templates
            Invitations     = @()
            ValidInvitation = $null
            PendingRequests = @($existingRequest)
            Relationships   = @()
            Group           = 'tenantGroupBank'
            Prefix          = 'Bnk'
        }
        $script:GetOrCreateInvitationCalls = 0
        Mock Get-GovernanceOnboardingPlan { $plan }
        Mock Assert-InvitationsEnabled {}
        Mock Get-GovernanceRelationship { @() }
        Mock Get-OrCreateGovernanceInvitation {
            $script:GetOrCreateInvitationCalls++
            [pscustomobject]@{
                Invitation   = [pscustomobject]@{ Id = 'invitation-new' }
                InvitationId = 'invitation-new'
                Created      = $true
                Reused       = $false
                Skipped      = $false
            }
        }
        Mock Confirm-GovernanceInvitation {
            [pscustomobject]@{ Id = 'invitation-new'; ExpirationUtc = [DateTime]::UtcNow.AddDays(1) }
        }
        Mock New-GovernanceInitialRequest {
            [pscustomobject]@{
                Sent                 = @(
                    [pscustomobject]@{ Template = $templates[0]; Kind = 'Initial'; RequestId = 'request-existing-1'; Request = $existingRequest }
                    [pscustomobject]@{ Template = $templates[1]; Kind = 'Initial'; RequestId = 'request-new-2'; Request = [pscustomobject]@{ Id = 'request-new-2'; PolicyId = 'tpl-2'; Status = 'pending' } }
                )
                InitialRequestsFound = 1
                Created              = 1
                Current              = 0
                FailedCount          = 0
                Problems             = @()
                Work                 = @([pscustomobject]@{ Template = $templates[1]; Kind = 'Initial' })
            }
        }
        Mock Invoke-GovernanceInitialRequestAcceptance {
            $accepted = @(
                [pscustomobject]@{ Template = $templates[0]; Kind = 'Initial'; RequestId = 'request-existing-1'; ExpectedVersion = 1 }
                [pscustomobject]@{ Template = $templates[1]; Kind = 'Initial'; RequestId = 'request-new-2'; ExpectedVersion = 1 }
            )
            [pscustomobject]@{
                Acceptance = [pscustomobject]@{ Accepted = $accepted; Skipped = @(); Failed = @(); Pending = 0; Stopped = $false; Problems = @() }
                Accepted   = $accepted
                Skipped    = @()
                Failed     = @()
                Verified   = $accepted
                Unverified = @()
            }
        }
        Mock Test-GovernanceOnboardingResult {
            [pscustomobject]@{ Complete = $true; Relationships = @(); Expected = $templates; Verified = @($templates); Missing = @() }
        }
        Mock Invoke-MemberGovernanceOperation {
            $memberSession = [pscustomobject]@{
                Engine     = $global:ToolkitTest.FakeEngine
                Kind       = 'Member'
                TenantFqdn = 'member.example.com'
                TenantId   = $global:ToolkitTest.MemberId
                Account    = 'admin@member.example.com'
            }
            Use-GovernanceSession -Session $memberSession -ScriptBlock {
                & $Operation $memberSession
            }
        }

        $result = @(
            Use-GovernanceSession -Session $masterSession -ScriptBlock {
                Invoke-GovernanceTenantOnboardingBatch -MasterSession $masterSession -Engine $global:ToolkitTest.FakeEngine -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -GovernedTenantFqdn 'member.example.com' -TimeoutSeconds 120 -Confirm:$false
            }
        )

        $result.Count | Should -Be 1
        $result[0].Status | Should -BeExactly 'Onboarded'
        $script:GetOrCreateInvitationCalls | Should -Be 1
        $result[0].InvitationCreated | Should -BeTrue
        $result[0].InitialRequestsFound | Should -Be 1
        $result[0].InitialRequestsCreated | Should -Be 1
    }

    It 'verifies an existing pending request against its accepted initial snapshot version rather than a later template version' {
        $masterSession = [pscustomobject]@{
            Engine     = $global:ToolkitTest.FakeEngine
            Kind       = 'Master'
            TenantFqdn = 'master.example.com'
            TenantId   = $global:ToolkitTest.MasterId
        }
        $template = [pscustomobject]@{ Id = 'tpl-1'; DisplayName = 'Bnk-Tier1-01'; Version = 2 }
        $accepted = [pscustomobject]@{
            Template        = $template
            Kind            = 'Initial'
            RequestId       = 'request-old'
            ExpectedVersion = 1
        }
        Mock Get-GovernanceRelationship {
            @(
                [pscustomobject]@{
                    id                = 'relationship-initial'
                    governingTenantId = $global:ToolkitTest.MasterId
                    governedTenantId  = $global:ToolkitTest.MemberId
                    status            = 'active'
                    policySnapshot    = [pscustomobject]@{ policyId = 'tpl-1'; version = '1' }
                }
            )
        }

        $verification = Use-GovernanceSession -Session $masterSession -ScriptBlock {
            Test-GovernanceOnboardingResult -MasterTenantId $global:ToolkitTest.MasterId -MemberTenantId $global:ToolkitTest.MemberId -RequiredTemplate @($template) -Accepted @($accepted)
        }

        $verification.Complete | Should -BeTrue
        @($verification.Verified).Count | Should -Be 1
        @($verification.Missing).Count | Should -Be 0
    }

    It 'returns AlreadyOnboarded from the focused onboarding script without Member authentication or mutation' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'AlreadyOnboarded'
        $result.Error | Should -BeNullOrEmpty
        $result.AuthenticationIdentity | Should -BeNullOrEmpty
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
    }

    It 'returns Skipped under -WhatIf without authenticating to the Member or mutating initial state' {
        $global:ToolkitTest.CustomRelationships = @()
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -WhatIf 6>$null

        $result.Status | Should -BeExactly 'Skipped'
        $result.Error | Should -BeNullOrEmpty
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
    }

    It 'onboards a NotOnboarded Member through invitation, initial request, acceptance and verification only' {
        $global:ToolkitTest.CustomRelationships = @()
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'Onboarded' -Because ([string] $result.Error)
        $result.InvitationCreated | Should -BeTrue
        $result.InitialRequestsCreated | Should -Be 1
        $result.RequestsAccepted | Should -Be 1
        $result.RelationshipsExpected | Should -Be 1
        $result.RelationshipsVerified | Should -Be 1
        $result.RequestsFailed | Should -Be 0
        $result.Error | Should -BeNullOrEmpty
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId, $global:ToolkitTest.MemberId)
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'POST' -and $_.Url -like '*/governanceInvitations'
            }).Count | Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'POST' -and $_.Url -like '*/governanceRequests'
            }).Count | Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'PATCH' -and $_.Url -like '*/governanceRequests/*'
            }).Count | Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'PATCH' -and $_.Url -like '*/governanceRelationships/*'
            }).Count | Should -Be 0
    }

    It 'resumes PendingOnboarding without recreating its existing initial request' {
        $existingRequest = [pscustomobject]@{
            id                 = 'req-existing-initial'
            governingTenantId  = $global:ToolkitTest.MasterId
            governedTenantId   = $global:ToolkitTest.MemberId
            status             = 'pending'
            expirationDateTime = [DateTime]::UtcNow.AddDays(2).ToString('o')
            policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
        }
        $global:ToolkitTest.CustomRelationships = @()
        $global:ToolkitTest.CustomMasterRequests = @($existingRequest)
        $global:ToolkitTest.CustomInvitations = @()
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'Onboarded'
        $result.InitialRequestsFound | Should -Be 1
        $result.InitialRequestsCreated | Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'POST' -and $_.Url -like '*/governanceRequests'
            }).Count | Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'POST' -and $_.Url -like '*/governanceInvitations'
            }).Count | Should -Be 0
    }

    It 'returns PendingOnboarding when the operator skips an initial request' {
        $global:ToolkitTest.CustomRelationships = @()
        $global:ToolkitTest.CustomMasterRequests = @(
            [pscustomobject]@{
                id                 = 'req-existing-initial'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                status             = 'pending'
                expirationDateTime = [DateTime]::UtcNow.AddDays(2).ToString('o')
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
        )
        Mock Approve-GovernanceRequest { 'Declined' }
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'PendingOnboarding'
        $result.RequestsSkipped | Should -Be 1
        $result.RequestsAccepted | Should -Be 0
        $result.RelationshipsVerified | Should -Be 0
        $result.Error | Should -BeNullOrEmpty
    }

    It 'returns Failed for an initial request Graph failure without treating onboarding as pending' {
        $global:ToolkitTest.CustomRelationships = @()
        Mock New-GovernanceRequest { throw 'Graph request creation failed' }
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'Failed'
        $result.RequestsFailed | Should -BeGreaterThan 0
        $result.Error | Should -Match 'konnte nicht angelegt'
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'PATCH' -and $_.Url -like '*/governanceRelationships/*'
            }).Count | Should -Be 0
    }

    It 'returns Failed when an accepted initial request cannot be verified in Master001' {
        $global:ToolkitTest.CustomRelationships = @()
        Mock Confirm-AcceptedRelationship {
            [pscustomobject]@{
                Verified   = @()
                Unverified = @($Accepted)
            }
        }
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'Failed'
        $result.RequestsAccepted | Should -Be 1
        $result.Error | Should -Match 'nicht als aktive Beziehung verifiziert'
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'PATCH' -and $_.Url -like '*/governanceRelationships/*'
            }).Count | Should -Be 0
    }

    It 'ignores an invalid supplied PIM duration when the Master role is already active' {
        $templates = @(
            & $script:LauncherPath -Action '2' -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RoleActivationDurationHours 9 -Prefix 'Bnk' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $templates.Count | Should -Be 1
        $templates[0].DisplayName | Should -BeExactly 'Bnk-Tier1-01'
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
    }
}
