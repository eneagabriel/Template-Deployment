#Requires -Modules Pester

BeforeAll {
    # Diese Entwicklungstests liegen außerhalb des Lieferordners; die Laufzeit wird aus
    # Template-Deployment-Atruvia\governanceRelationships geladen.
    $script:RelationshipsRoot = [System.IO.Path]::GetFullPath((Join-Path -Path $PSScriptRoot -ChildPath '..\..\Template-Deployment-Atruvia\governanceRelationships'))
    $script:ToolkitRoot = Join-Path -Path $script:RelationshipsRoot -ChildPath 'GovernanceToolkit'
    $script:LauncherPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Start-GovernanceToolkit.ps1'
    $script:EndToEndPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceRelationship.ps1'

    . $script:LauncherPath

    # Feste Konsolenbreite: Umbruch und Zählerpackung hängen sonst von der Breite des Test-Hosts ab.
    $script:ConsoleWidthOverride = 400
    $script:PreviousConsoleWidthVariable = $env:GOVERNANCE_CONSOLE_WIDTH
    $env:GOVERNANCE_CONSOLE_WIDTH = '400'

    # Zerlegt gepackte Zählerzeilen ("A: 1 | B: 2") wieder in einzelne Zähler für Zählerprüfungen.
    function Get-CounterItem {
        param([string[]] $Line)

        return @($Line | ForEach-Object { [string] $_ -split ' \| ' } | ForEach-Object { $_.Trim() })
    }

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
        $compareText | Should -Match '(?s)operationParameters = @\{.*Invoke-GovernanceRelationshipComparison'
        $compareText | Should -Match '(?s)SkipMemberLimit\s*=\s*\$true.*Invoke-MasterGovernanceOperation @operationParameters'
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

    It 'keeps the visible relationship inventory script free of comparison and governance mutation calls' {
        $relationshipScript = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        $scriptText = [System.IO.File]::ReadAllText($relationshipScript)

        foreach ($forbidden in @(
                'Invoke-GovernanceRelationshipComparison'
                'Get-ReconciliationPlan'
                'New-GovernanceRequest'
                'Approve-GovernanceRequest'
                'Get-GovernanceInvitation'
                'New-GovernanceInvitation'
                'Invoke-TerminationPhase'
                'Remove-GovernanceRelationship'
                "Method 'POST'"
                "Method 'PATCH'"
                "Method 'DELETE'"
            )) {
            $scriptText | Should -Not -Match [regex]::Escape($forbidden)
        }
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
            'MemberName', 'MemberTenantFqdn', 'MemberTenantId', 'Status', 'Reason', 'InvitationId', 'InvitationCreated',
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

    It 'documents available target operations, planned operations and legacy direct actions separately' {
        $readmePath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'README.md'
        $readme = [System.IO.File]::ReadAllText($readmePath)

        # Die Erwartungen folgen dem überarbeiteten Betreiber-README und prüfen nur betreiberrelevante Aussagen. Interne
        # Planer- und Ergebniswerte (Items-Sammlung, PlanConsistency, Verifikationsregeln, Request-Klassifikation,
        # AcceptedAwaitingVerification, CorrelationAmbiguous) werden bewusst nicht im README festgeschrieben.
        $readme | Should -Match 'Invoke-GovernanceTenantOnboarding.*Verfügbar'
        $readme | Should -Match 'Get-GovernanceTemplate.*Verfügbar'
        $readme | Should -Match '\[3\].*Get-GovernanceRelationship.*Verfügbar'
        $readme | Should -Match '\[5\].*Update-GovernanceRelationship.*Verfügbar'
        $readme | Should -Match '\[6\].*Remove-GovernanceRelationshipCandidate.*Verfügbar'
        $readme | Should -Match '\[7\].*Remove-GovernanceRelationship.*In Vorbereitung'
        $readme | Should -Match 'frisches Assessment aus Option `\[4\]`'
        $readme | Should -Match '(?s)historischen direkten `-Action`-Werte sind zwei getrennte Dispatch-Systeme.*\| `5` \| `Compare-GovernanceRelationship\.ps1` im Legacy-Vertrag \|'
        $readme | Should -Match 'Inkonsistente Pläne werden nicht ausführbar angeboten'
        $readme | Should -Match 'Historische Requests mit `accepted`, `rejected` oder `expired` sind Audit-Historie'
        $readme | Should -Match 'blockieren keine erforderliche\s+Neuerstellung'
        $readme | Should -Match '\| `OtherGroup` \| ausgeschlossen, kein Fehler \|'
        $readme | Should -Match '\| `Orphan`, `Empty` \| keine Änderung; an Option `\[6\]` verweisen \|'
        $readme | Should -Match '## Historische Kompatibilität'
        $readme | Should -Match '(?s)\| `3` \| `Get-GovernanceRelationship\.ps1` für alle Beziehungen \|.*\| `11` \| `Invoke-GovernanceRelationship\.ps1` für alle Member \|'
        $readme | Should -Match 'nicht mit den sichtbaren Menünummern gleichzusetzen'
        $readme | Should -Match '(?s)Option `\[7\]` zeigt ausschließlich den Hinweis `FUNKTION IN VORBEREITUNG`.*sendet keine Microsoft-Graph-Anfrage'

        # Option [5]: Tasten der Request-Bestätigung und ihre Reichweite, Blockierung trotz aktueller Beziehung,
        # 60-Minuten-Verifikationsfenster, getrennte Blockierungszähler und ausgewiesener Beziehungsübergang.
        $confirmation = [regex]::Match($readme, '(?s)### Bestätigung der Requests\r?\n(.*?)\r?\n### ').Groups[1].Value
        $confirmation | Should -Match '(?s)`\[J\]` diesen Request annehmen.*`\[A\]`.*`\[N\]` diesen Request ablehnen.*`\[K\]`.*`\[S\]`.*`\[\?\]` Hilfe'
        $confirmation | Should -Match '`\[A\]` und `\[K\]` gelten nur für den aktuellen Member'
        $confirmation | Should -Match 'Nach `\[S\]` bleiben alle noch nicht angenommenen Requests offen, auch die der folgenden Member'
        $readme | Should -Match 'Ein offener Request für eine bereits aktuelle Beziehung wird nicht automatisch angenommen; das Element wird blockiert'
        $readme | Should -Match 'höchstens 60 Minuten alt ist und noch keine sichtbare Beziehung hat, wird zuerst im Master verifiziert, bevor ein neuer Request erstellt wird'
        $readme | Should -Match '`Blockierte Member` \(keine ausführbare Arbeit wegen blockierter Elemente\) von `Blockierte Elemente`'
        $readme | Should -Match '(?s)Beziehungsübergang.*`InPlaceUpdated`.*`CreatedNewRelationship`'
    }
}

AfterAll {
    $env:GOVERNANCE_CONSOLE_WIDTH = $script:PreviousConsoleWidthVariable
}

Describe 'Operator menu display and routing' {
    BeforeEach {
        $script:ConsoleLastLineKind = 'Text'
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

    It 'scopes request A/K state to the current batch and clears it on reset' {
        Reset-GovernanceRequestAcceptanceConfirmation
        $allUi = New-FakeHostUi -Answers @('A')
        Read-GovernanceRequestAcceptanceDecision -Target 'Request 1' -HostUi $allUi |
            Should -BeExactly 'Proceed'
        Read-GovernanceRequestAcceptanceDecision -Target 'Request 2' -HostUi $allUi |
            Should -BeExactly 'Proceed'
        $allUi.ReadCount | Should -Be 1

        Reset-GovernanceRequestAcceptanceConfirmation
        $noneUi = New-FakeHostUi -Answers @('K')
        Read-GovernanceRequestAcceptanceDecision -Target 'Request 3' -HostUi $noneUi |
            Should -BeExactly 'Decline'
        Read-GovernanceRequestAcceptanceDecision -Target 'Request 4' -HostUi $noneUi |
            Should -BeExactly 'Decline'
        $noneUi.ReadCount | Should -Be 1

        Reset-GovernanceRequestAcceptanceConfirmation
        $newMemberUi = New-FakeHostUi -Answers @('J')
        Read-GovernanceRequestAcceptanceDecision -Target 'Member 2 Request 1' -HostUi $newMemberUi |
            Should -BeExactly 'Proceed'
        $newMemberUi.ReadCount | Should -Be 1
    }

    It 'uses unambiguous W/R/A labels for post-PIM role propagation: <Choice>' -ForEach @(
        @{ Choice = 'W'; Expected = 'Wait' }
        @{ Choice = 'R'; Expected = 'Retry' }
        @{ Choice = 'A'; Expected = 'Abort' }
    ) {
        $ui = New-FakeHostUi -Answers @($Choice)
        $parameters = @{
            RoleEntry          = [pscustomobject]@{
                RoleName         = 'Tenant Governance Administrator'
                RoleDefinitionId = $script:TgaRoleId
            }
            TenantFqdn         = 'member.example.com'
            Account            = 'admin@member.example.com'
            ActivationStartUtc = [DateTime]::UtcNow.AddMinutes(-5)
            ActivationEndUtc   = [DateTime]::UtcNow.AddHours(2)
            Attempt            = 1
            MaximumAttempts    = 3
            HostUi             = $ui
        }

        $captured = @(Read-GovernanceRolePropagationDecision @parameters *>&1)
        $decision = @($captured | Where-Object { $_ -is [string] })[-1]
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $decision | Should -BeExactly $Expected
        @($lines | Where-Object { $_ -eq '[W] 10 Sekunden warten und Token erneut anfordern' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq '[R] Token jetzt erneut anfordern' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq '[A] Vorgang abbrechen' }).Count | Should -Be 1
        ($lines -join [Environment]::NewLine) | Should -Match 'Versuch 1 von 3'
        ($lines -join [Environment]::NewLine) | Should -Match 'PIM-Rolle „Tenant Governance Administrator“'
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

    It 'renders the compact menu with categories, options 1-7, the planned option 7 and Q/help' {
        $captured = Show-GovernanceToolkitMenu *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $joined = $lines -join "`n"
        $plainLines = @($lines | ForEach-Object { $_.Trim() })

        $plainLines | Should -Contain 'ONBOARDING'
        $plainLines | Should -Contain 'ERMITTLUNG'
        $plainLines | Should -Contain 'BEZIEHUNGSPFLEGE'
        $plainLines | Should -Contain 'BEREINIGUNG'
        $plainLines | Should -Not -Contain 'ERMITTLUNG UND VERGLEICH'
        $plainLines | Should -Not -Contain 'ANFRAGEN UND ABGLEICH'
        $plainLines | Should -Not -Contain 'VOLLSTÄNDIGER ABLAUF'
        $plainLines | Should -Contain '[1] Member onboarden'
        $plainLines | Should -Contain '[2] Templates anzeigen'
        $plainLines | Should -Contain '[3] Beziehungen anzeigen'
        $plainLines | Should -Contain '[4] Beziehungen vergleichen'
        $plainLines | Should -Contain '[5] Beziehungen aktualisieren'
        $plainLines | Should -Contain '[6] Verwaiste/leere Beziehungen beenden'
        $plainLines | Should -Contain '[7] Beziehungen gezielt beenden (In Vorbereitung)'
        $plainLines | Should -Contain '[Q] Beenden | [?] Hilfe'
        @($plainLines | Where-Object { $_ -like '*In Vorbereitung*' }).Count | Should -Be 1
        $plainLines | Should -Not -Contain 'GOVERNANCE RELATIONSHIP TOOLKIT'
        $plainLines | Should -Not -Contain 'DISCOVERY'
        $plainLines | Should -Not -Contain 'RECONCILIATION'
        $plainLines | Should -Not -Contain 'END-TO-END'
        $plainLines | Should -Not -Contain 'DIAGNOSE'
        $joined | Should -Not -Match '\[8\]|\[9\]|\[10\]|\[11\]'
        $joined | Should -Not -Match 'Vorhandene Governance Policy Templates anzeigen'
        $joined | Should -Not -Match 'AzureApiEngine'

        # Kompakt: keine Funktionsnamen, keine Beschreibungen, keine Trennlinien und höchstens fünf Leerzeilen.
        $joined | Should -Not -Match 'Get-Governance|Invoke-Governance|Compare-Governance|Update-Governance|Remove-Governance'
        $joined | Should -Not -Match '3-Wege-Handshake|Filter: aktiv, beendet oder alle'
        @($plainLines | Where-Object { $_ -match '^-{3,}$|^={3,}$' }).Count | Should -Be 0
        @($plainLines | Where-Object { $_ -eq '' }).Count | Should -BeLessOrEqual 6
        $plainLines.Count | Should -BeLessOrEqual 20

        $displayedNumbers = @(
            [regex]::Matches($joined, '(?m)^\s*\[(?<Number>\d+)\]') |
                ForEach-Object { $_.Groups['Number'].Value }
        )
        $displayedNumbers | Should -Be @('1', '2', '3', '4', '5', '6', '7')
        @($displayedNumbers | Select-Object -Unique).Count | Should -Be 7

        $definitions = @(Get-GovernanceToolkitMenuOperation)
        @($definitions.Name | Select-Object -Unique).Count | Should -Be 7
        @($definitions | Where-Object { $_.Availability -eq 'Available' } | ForEach-Object { $_.Number }) |
            Should -Be @('1', '2', '3', '4', '5', '6')
        @($definitions | Where-Object { $_.Availability -eq 'Planned' } | ForEach-Object { $_.Number }) |
            Should -Be @('7')
        @($definitions | Where-Object { $_.Availability -eq 'Available' } | ForEach-Object { $_.ScriptName }) |
            Should -Be @(
                'Invoke-GovernanceTenantOnboarding.ps1'
                'Get-GovernanceTemplate.ps1'
                'Get-GovernanceRelationship.ps1'
                'Compare-GovernanceRelationship.ps1'
                'Update-GovernanceRelationship.ps1'
                'Remove-GovernanceRelationshipCandidate.ps1'
            )
        @($definitions | Where-Object { $_.Availability -eq 'Available' } | ForEach-Object { $_.Handler }) |
            Should -Be @(
                'Invoke-GovernanceToolkitSelection'
                'Invoke-GovernanceToolkitSelection'
                'Invoke-GovernanceRelationshipInventoryMenuOperation'
                'Invoke-GovernanceComparisonMenuOperation'
                'Invoke-GovernanceUpdateMenuOperation'
                'Invoke-GovernanceCleanupMenuOperation'
            )
        @($definitions | Where-Object { $_.Availability -eq 'Planned' -and $_.ScriptName }).Count | Should -Be 0
        @($definitions | Where-Object { $_.Availability -eq 'Planned' -and $_.Handler }).Count | Should -Be 0
    }

    It 'shows the original function names and detailed descriptions in the help display and keeps option 7 planned' {
        $captured = Show-GovernanceToolkitHelp *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'HILFE'
        $lines | Should -Contain '[1] Invoke-GovernanceTenantOnboarding'
        $lines | Should -Contain 'Noch nicht verwaltete Member-Tenants über den 3-Wege-Handshake onboarden'
        $lines | Should -Contain '[2] Get-GovernanceTemplate'
        $lines | Should -Contain 'Alle Governance Policy Templates im Master anzeigen, einschließlich'
        $lines | Should -Contain 'verwalteter, nicht nachverfolgter und System-Templates'
        $lines | Should -Contain '[3] Get-GovernanceRelationship'
        $lines | Should -Contain 'Governance-Beziehungen für alle oder einen bestimmten Member anzeigen'
        $lines | Should -Contain 'Filter: aktiv, beendet oder alle'
        $lines | Should -Contain '[4] Compare-GovernanceRelationship'
        $lines | Should -Contain 'Bestehende Beziehungen mit den aktuellen Templates vergleichen'
        $lines | Should -Contain '[5] Update-GovernanceRelationship'
        $lines | Should -Contain 'Fehlende oder veraltete Beziehungen aktualisieren'
        $lines | Should -Contain '[6] Remove-GovernanceRelationshipCandidate'
        $lines | Should -Contain 'Verwaiste oder leere Beziehungen nach Bestätigung beenden'
        $lines | Should -Contain '[7] Remove-GovernanceRelationship'
        $lines | Should -Contain 'Eine oder alle aktiven Beziehungen eines Members nach Bestätigung beenden'
        $lines | Should -Contain '[Q] Toolkit beenden'
        @($lines | Where-Object { $_ -eq 'Status: In Vorbereitung' }).Count | Should -Be 1
        $statusIndex = [Array]::IndexOf($lines, 'Status: In Vorbereitung')
        $lines[$statusIndex - 2] | Should -BeExactly '[7] Remove-GovernanceRelationship'
        @($lines | Where-Object { $_ -match '^\[\d+\]' }).Count | Should -Be 7
    }

    It 'shows the help on [?] and keeps asking for the main menu selection' {
        $ui = New-FakeHostUi -Answers @('?', '3')

        $captured = @(Read-GovernanceToolkitMenuSelection -HostUi $ui *>&1)
        $choice = @($captured | Where-Object { $_ -is [string] })[-1]
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $choice | Should -BeExactly '3'
        $ui.ReadCount | Should -Be 2
        $lines | Should -Contain 'HILFE'
        $lines | Should -Contain '[3] Get-GovernanceRelationship'
        @($lines | Where-Object { $_ -like '*Auswahl:*' }).Count | Should -Be 2
        @($lines | Where-Object { $_ -like '*Bitte eine gültige Menüoption eingeben*' }).Count | Should -Be 0
    }

    It 'shows the reusable planned-operation screen and accepts H/h after repeating invalid input: <_>' -ForEach @(
        'H'
        'h'
    ) {
        Mock Invoke-GovernanceToolkitScript {}
        Mock Connect-GovernanceTenant {}
        Mock Invoke-Graph {}
        $operation = Get-GovernanceToolkitMenuOperation -Number '5'
        $ui = New-FakeHostUi -Answers @('', 'x', $_)

        $captured = @(Show-GovernancePlannedOperation -Operation $operation -HostUi $ui *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'FUNKTION IN VORBEREITUNG'
        $lines | Should -Contain 'Funktion: Update-GovernanceRelationship'
        $lines | Should -Contain 'Ziel:     Fehlende oder veraltete Beziehungen aktualisieren'
        $lines | Should -Contain 'Es wurden keine Änderungen in Microsoft Entra vorgenommen.'
        $lines | Should -Contain '[H] Hauptmenü'
        @($lines | Where-Object { $_ -like '*Bitte [[]H] eingeben, um zum Hauptmenü zurückzukehren.*' }).Count |
            Should -Be 2
        @($lines | Where-Object { $_ -like '*Auswahl:*' }).Count | Should -Be 3
        @($captured | Where-Object {
                $null -ne $_.PSObject.Properties['Member'] -or
                $null -ne $_.PSObject.Properties['MemberTenantFqdn'] -or
                $null -ne $_.PSObject.Properties['Marker'] -or
                $null -ne $_.PSObject.Properties['Status']
            }).Count | Should -Be 0
        $ui.ReadCount | Should -Be 3
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'selects all relationships in the Master by default and maps scope choices <Answer>' -ForEach @(
            @{ Answer = ''; Expected = 'AllInMaster' }
            @{ Answer = '1'; Expected = 'AllInMaster' }
            @{ Answer = '2'; Expected = 'ConfiguredMembers' }
            @{ Answer = '3'; Expected = 'OneMember' }
        @{ Answer = 'h'; Expected = $null }
    ) {
        $ui = New-FakeHostUi -Answers @($Answer)

        $scope = Read-GovernanceRelationshipScope -HostUi $ui

        $scope | Should -Be $Expected
        $ui.ReadCount | Should -Be 1
    }

    It 'repeats invalid relationship scope input with the exact warning' {
        $ui = New-FakeHostUi -Answers @('x', '3')

        $captured = @(Read-GovernanceRelationshipScope -HostUi $ui *>&1)
        $scope = @($captured | Where-Object { $_ -is [string] })[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        $scope | Should -BeExactly 'OneMember'
        @($lines | Where-Object { $_ -like '*Bitte einen gültigen Beziehungsumfang auswählen.*' }).Count |
            Should -Be 1
        $ui.ReadCount | Should -Be 2
    }

    It 'selects exactly one configured Member by position without accepting arbitrary FQDNs' {
        $members = @(
            [pscustomobject]@{ MemberName = 'Member002'; MemberTenantFqdn = 'member2.example.com'; TenantId = 'id-2' }
            [pscustomobject]@{ MemberName = 'Member001'; MemberTenantFqdn = 'member1.example.com'; TenantId = 'id-1' }
        )
        $ui = New-FakeHostUi -Answers @('unknown.example.com', '2')

        $captured = @(
            Read-GovernanceConfiguredMemberSelection -ConfiguredMember $members -HostUi $ui *>&1
        )
        $selected = @(
            $captured | Where-Object {
                $null -ne $_.PSObject.Properties['MemberTenantFqdn']
            }
        )[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        $selected.MemberTenantFqdn | Should -BeExactly 'member1.example.com'
        @($lines | Where-Object { $_ -eq '[1] Member002 | member2.example.com' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq '[2] Member001 | member1.example.com' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -like '*Bitte einen gültigen konfigurierten Member auswählen.*' }).Count |
            Should -Be 1
        $ui.ReadCount | Should -Be 2
    }

    It 'renders exactly one German title across the authenticated header and menu' {
        $captured = & {
            Write-GovernanceToolkitHeader -SessionContext $script:FakeStartupContext -PowerShellVersion '7.6.10'
            Show-GovernanceToolkitMenu
        } *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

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

        $trimmed = @($lines | ForEach-Object { $_.Trim() })

        @($trimmed | Where-Object { $_ -eq 'AUSGABE ABGESCHLOSSEN' }).Count | Should -Be 1
        $trimmed | Should -Contain 'Vorgang: Governance-Beziehungen anzeigen'
        $trimmed | Should -Contain 'Angezeigte Ergebnisse: 4'
        $trimmed | Should -Contain '[H] Hauptmenü'
        $trimmed | Should -Not -Contain '[Q] Toolkit beenden'
        $trimmed | Should -Not -Contain '[H] Zurück zum Hauptmenü'
        @($trimmed | Where-Object { $_ -eq ('=' * 73) }).Count | Should -Be 0
        $trimmed | Should -Contain 'HAUPTMENÜ'
        $trimmed.IndexOf('AUSGABE ABGESCHLOSSEN') | Should -BeLessThan $trimmed.IndexOf('HAUPTMENÜ')
        $ui.ReadCount | Should -Be 1
    }

    It 'uses one central visible space after every completion label colon without changing counts' {
        $ui = New-FakeHostUi -Answers @('H')
        $summary = @(
            [pscustomobject]@{ Label = 'Onboarding ausstehend'; Count = 0 }
            [pscustomobject]@{ Label = 'Member mit Handlungsbedarf'; Count = 0 }
            [pscustomobject]@{ Label = 'Abgelehnte Kandidaten'; Count = 1 }
        )
        $captured = @(
            Show-GovernanceOperationCompletion -OperationName 'Test' -Summary $summary -HostUi $ui *>&1
        )
        $lines = @(Get-CapturedConsoleLines -Output $captured)
        $joined = $lines -join [Environment]::NewLine

        $joined | Should -Match 'Onboarding ausstehend:\s+0'
        $joined | Should -Match 'Member mit Handlungsbedarf:\s+0'
        $joined | Should -Match 'Abgelehnte Kandidaten:\s+1'
        @($lines | Where-Object { $_ -match ':(\d)' }).Count | Should -Be 0

        $counts = @($summary | ForEach-Object { [int] $_.Count })
        $counts | Should -Be @(0, 0, 1)
    }

    It 'repeats the completion prompt for empty and invalid input without throwing' {
        $ui = New-FakeHostUi -Answers @('', 'x', 'H')

        $captured = @(Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -ResultCount 0 -ResultLabel 'Angezeigte Templates' -HostUi $ui *>&1)
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($lines | Where-Object { $_ -like '*Bitte [[]H] eingeben, um zum Hauptmenü zurückzukehren.*' }).Count | Should -Be 2
        @($lines | Where-Object { $_ -like '*Auswahl:*' }).Count | Should -Be 3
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
        (Get-GovernanceToolkitOperationIdentity -Selection '3').ResultLabel |
            Should -BeExactly 'Angezeigte Beziehungen'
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

        $joined | Should -Match 'Historische Direktaktion -Action 6 verwenden, um 2 Governance-Requests anzulegen\.'
        $joined | Should -Match '1 ausstehende Governance-Requests'
        $joined | Should -Match 'Historische Direktaktion -Action 7 verwenden'
        $joined | Should -Match '1 verwaiste oder leere Beziehungen'
        $joined | Should -Match 'Option \[6\] Remove-GovernanceRelationshipCandidate verwenden, um die Beendigungskandidaten zu prüfen\.'
        $joined | Should -Not -Match 'Option \[(7|9)\]'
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
        $joined | Should -Not -Match 'Option \[6\]|Option \[7\]|Option \[9\]|Direktaktion'
    }

    It 'routes actionable assessment results to available visible option 5' {
        $result = @([pscustomobject]@{
                Member              = 'member1.example.com'
                MemberTenantFqdn    = 'member1.example.com'
                MemberTenantId      = 'id-1'
                AssessmentState     = 'Maintenance'
                MaintenanceEligible = $true
                Counts              = [pscustomobject]@{
                    Current        = 0
                    Missing        = 1
                    Stale          = 0
                    PendingRequest = 0
                    Orphan         = 0
                    Empty          = 0
                    OtherGroup     = 0
                }
                Assessments         = @(
                    [pscustomobject]@{
                        TemplateDisplayName = 'Bnk-Tier0-01'
                        TemplateId          = 'tpl-1'
                        RelationshipState   = 'Missing'
                        RequestState        = 'None'
                        DesiredTemplateVersion = 2
                        TemplateEmpty       = $false
                        ClassificationReason = 'Für das Template fehlt eine aktive Governance-Beziehung.'
                    }
                )
                Error               = ''
            })

        $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $result *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join [Environment]::NewLine

        # Missing bleibt ein Bewertungsbefund und erscheint als rein informatives Bereitstellungsangebot ohne Auswahl.
        $joined | Should -Match 'Optional bereitstellen:'
        $joined | Should -Match '1\. Bnk-Tier0-01 \| v2'
        $joined | Should -Not -Match 'Option \[5\].*sobald die Funktion aktiviert ist'
        $joined | Should -Not -Match 'Aktualisieren:'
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

    It 'rejects selections outside the legacy direct 1-11 range: <_>' -ForEach @('0', '12', '13') {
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

    It 'maps comparison scope choice <Choice> to <Expected>' -ForEach @(
        @{ Choice = ''; Expected = 'AllMaintenanceMembers' }
        @{ Choice = '1'; Expected = 'AllMaintenanceMembers' }
        @{ Choice = '2'; Expected = 'OneMaintenanceMember' }
        @{ Choice = 'H'; Expected = $null }
    ) {
        $ui = New-FakeHostUi -Answers @($Choice)

        Read-GovernanceComparisonScope -HostUi $ui | Should -BeExactly $Expected
    }

    It 'maps update scope choice <Choice> to <Expected>' -ForEach @(
        @{ Choice = ''; Expected = 'AllMaintenanceMembers' }
        @{ Choice = '1'; Expected = 'AllMaintenanceMembers' }
        @{ Choice = '2'; Expected = 'OneMaintenanceMember' }
        @{ Choice = 'H'; Expected = $null }
    ) {
        $ui = New-FakeHostUi -Answers @($Choice)

        Read-GovernanceUpdateScope -HostUi $ui | Should -BeExactly $Expected
    }

    It 'requires F to continue and A to abort an update plan' -ForEach @(
        @{ Choice = 'F'; Expected = 'Continue' }
        @{ Choice = 'A'; Expected = 'Abort' }
    ) {
        $ui = New-FakeHostUi -Answers @($Choice)

        Read-GovernanceUpdatePlanDecision -MemberPlan @() -HostUi $ui |
            Should -BeExactly $Expected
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

    It 'does not show an operation completion block when H leaves the visible option 3 scope submenu' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceOperationCompletion {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitScript {}
        Mock Get-GovernanceConfiguredMemberMetadata {
            @([pscustomobject]@{
                    Order = 1
                    MemberName = 'Member 1'
                    MemberTenantFqdn = 'member1.example.com'
                    TenantPrimaryDomain = 'member1.example.com'
                    TenantId = 'id-1'
                })
        }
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
        'structured failed assessment result'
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
        $failedAssessmentResult = [pscustomobject]@{ Member = 'member-assessment-failed.example.com'; AssessmentState = 'Failed'; Error = 'Failed' }
        $operationOutput = switch ($shape) {
            'Governance Policy Template' { @($template) }
            'relationship' { @($relationship) }
            'structured successful Member result' { @($successResult) }
            'structured failed Member result' { @($failedResult) }
            'structured failed onboarding result' { @($failedOnboardingResult) }
            'structured failed assessment result' { @($failedAssessmentResult) }
            'mixed business and Member output' { @($template, $relationship, $successResult, $failedResult) }
            'null output' { $null }
            'empty output' { @() }
        }

        $failed = @(
            Get-GovernanceFailedMemberResult -Output $operationOutput
        )

        if ($shape -in @('structured failed Member result', 'structured failed onboarding result', 'structured failed assessment result', 'mixed business and Member output')) {
            $failed.Count | Should -Be 1
            if ($shape -eq 'structured failed onboarding result') {
                $failed[0].MemberTenantFqdn | Should -BeExactly 'member-onboarding-failed.example.com'
            }
            elseif ($shape -eq 'structured failed assessment result') {
                $failed[0].Member | Should -BeExactly 'member-assessment-failed.example.com'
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
            Description      = 'Governance-Rollen und Anwendungen für Bank-Member'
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
            Detailed            = $true
        }
        $captured = Write-GovernanceTemplateList @listParameters *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $joined = $lines -join [Environment]::NewLine

        $lines | Should -Contain 'Bnk-Tier0-01'
        $lines | Should -Contain 'Bnk-Tier1-01'
        $lines | Should -Contain 'Template-ID: tpl-first'
        $lines | Should -Contain 'Beschreibung: Governance-Rollen und Anwendungen für Bank-Member'
        $lines | Should -Contain 'Version: 2 | Tier: 0 | Teil: 1'
        $lines | Should -Contain 'Rollenzuweisungen: 2 | Anwendungszuweisungen: 1'
        $lines | Should -Contain 'Version: 3 | Tier: 1 | Teil: 1'
        $lines | Should -Contain 'Rollenzuweisungen: 0 | Anwendungszuweisungen: 0'
        @($lines | Where-Object { $_ -in @('Version: 2', 'Rollenzuweisungen: 2', 'Anwendungszuweisungen: 1') }).Count | Should -Be 0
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

    It 'renders unavailable template assignments separately from supplied empty collections' {
        $template = [pscustomobject]@{
            Id                                      = 'tpl-unavailable'
            DisplayName                             = 'Bnk-Tier1-01'
            Description                             = 'Unvollständige Graph-Antwort'
            Version                                 = 1
            Tier                                    = 1
            Part                                    = 1
            RoleCount                               = 0
            ApplicationCount                        = 0
            RoleAssignmentsAvailable                = $false
            RoleAssignmentsState                    = 'Unavailable'
            RoleAssignmentsIssue                    = 'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
            ApplicationAssignmentsAvailable         = $false
            ApplicationAssignmentsState             = 'Unavailable'
            ApplicationAssignmentsIssue             = 'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
            delegatedAdministrationRoleAssignments  = @()
            multiTenantApplicationsToProvision      = @()
        }

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template @($template) -Detailed *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'Beschreibung: Unvollständige Graph-Antwort'
        @($lines | Where-Object { $_ -eq 'Rollenzuweisungen: nicht verfügbar | Anwendungszuweisungen: nicht verfügbar' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq 'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.' }).Count |
            Should -Be 2
        @($lines | Where-Object { $_ -like '*Rollenzuweisungen: 0*' -or $_ -like '*Anwendungszuweisungen: 0*' }).Count | Should -Be 0
        $lines | Should -Not -Contain 'Keine Rollenzuweisungen vorhanden.'
        $lines | Should -Not -Contain 'Keine Anwendungszuweisungen vorhanden.'
    }

    It 'renders the complete template inventory as a compact non-interactive list in normal mode' {
        $templates = @(
            [pscustomobject]@{
                Id               = 'tpl-bnk-0'
                DisplayName      = 'Bnk-Tier0-01'
                Version          = 4
                Tier             = 0
                Part             = 1
                RoleCount        = 4
                ApplicationCount = 1
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g1' }; roleTemplates = @([pscustomobject]@{ id = 'r1' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g2' }; roleTemplates = @([pscustomobject]@{ id = 'r2' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g3' }; roleTemplates = @([pscustomobject]@{ id = 'r3' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g4' }; roleTemplates = @([pscustomobject]@{ id = 'r4' }) }
                )
                multiTenantApplicationsToProvision = @(
                    [pscustomobject]@{ appId = 'app-1' }
                )
            }
            [pscustomobject]@{
                Id               = 'tpl-bnk-1'
                DisplayName      = 'Bnk-Tier1-01'
                Version          = 2
                Tier             = 1
                Part             = 1
                RoleCount        = 2
                ApplicationCount = 0
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g5' }; roleTemplates = @([pscustomobject]@{ id = 'r5' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g6' }; roleTemplates = @([pscustomobject]@{ id = 'r6' }) }
                )
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'tpl-bnk-3'
                DisplayName      = 'Bnk-Tier3-01'
                Version          = 1
                Tier             = 3
                Part             = 1
                RoleCount        = 1
                ApplicationCount = 0
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g7' }; roleTemplates = @([pscustomobject]@{ id = 'r7' }) }
                )
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'tpl-app-1'
                DisplayName      = 'App-Tier1-Demo-AppTemplate-01'
                Version          = 2
                RoleCount        = 0
                ApplicationCount = 1
                TemplateManagementState = 'UntrackedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @(
                    [pscustomobject]@{ appId = 'app-2' }
                )
            }
            [pscustomobject]@{
                Id               = 'tpl-lab-1'
                DisplayName      = 'LAB-DirectoryReaders'
                Version          = 1
                RoleCount        = 1
                ApplicationCount = 0
                TemplateManagementState = 'UntrackedTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g8' }; roleTemplates = @([pscustomobject]@{ id = 'r8' }) }
                )
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'tpl-nikita'
                DisplayName      = "Nikita`s App"
                Version          = 1
                RoleCount        = 0
                ApplicationCount = 1
                TemplateManagementState = 'UntrackedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @(
                    [pscustomobject]@{ appId = 'app-3' }
                )
            }
            [pscustomobject]@{
                Id               = 'default'
                DisplayName      = 'Default'
                Version          = 5
                RoleCount        = 1
                ApplicationCount = 0
                TemplateManagementState = 'DefaultTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g9' }; roleTemplates = @([pscustomobject]@{ id = 'r9' }) }
                )
                multiTenantApplicationsToProvision = @()
            }
        )

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template $templates -Scope 'All' *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'TEMPLATE-INVENTAR'
        $lines | Should -Contain '-----------------'
        $lines | Should -Contain 'VERWALTET (Bnk/Atr/Rss)'
        $lines | Should -Contain 'NICHT NACHVERFOLGT'
        $lines | Should -Contain 'SYSTEM (default)'
        $lines | Should -Contain 'Bnk-Tier0-01 | v4 | Rollen: 4 | Apps: 1'
        $lines | Should -Contain 'Bnk-Tier1-01 | v2 | Rollen: 2 | Apps: 0'
        $lines | Should -Contain 'Bnk-Tier3-01 | v1 | Rollen: 1 | Apps: 0'
        $lines | Should -Contain 'App-Tier1-Demo-AppTemplate-01 | v2 | Rollen: 0 | Apps: 1'
        $lines | Should -Contain 'LAB-DirectoryReaders | v1 | Rollen: 1 | Apps: 0'
        $lines | Should -Contain "Nikita`s App | v1 | Rollen: 0 | Apps: 1"
        $lines | Should -Contain 'Default | v5 | Rollen: 1 | Apps: 0'
        @($lines | Where-Object { $_ -match '^\[\d+\] ' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Template-ID:*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Rollen-ID:*' -or $_ -like '*Gruppen-ID:*' -or $_ -like '*Anwendungs-ID*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Berechtigung:*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*[D] Details*' -or $_ -like '*[E] Auswählen*' -or $_ -like '*[+] Technische Details*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*[H] Hauptmenü*' }).Count | Should -Be 0
    }

    It 'renders unavailable template counts as Nicht verfügbar in compact mode' {
        $template = [pscustomobject]@{
            Id                                      = 'tpl-unavailable'
            DisplayName                             = 'Bnk-Tier1-01'
            Version                                 = 1
            RoleCount                               = 0
            ApplicationCount                        = 0
            RoleAssignmentsAvailable                = $false
            RoleAssignmentsState                    = 'Unavailable'
            RoleAssignmentsIssue                    = 'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
            ApplicationAssignmentsAvailable         = $false
            ApplicationAssignmentsState             = 'Unavailable'
            ApplicationAssignmentsIssue             = 'Die Eigenschaft wurde von Microsoft Graph nicht geliefert.'
            delegatedAdministrationRoleAssignments  = @()
            multiTenantApplicationsToProvision      = @()
        }

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template @($template) *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'Bnk-Tier1-01 | v1 | Rollen: Nicht verfügbar | Apps: Nicht verfügbar'
        @($lines | Where-Object { $_ -like '*Rollen: 0*' -or $_ -like '*Apps: 0*' }).Count | Should -Be 0
    }

    It 'renders malformed and unknown templates with a concise warning in compact mode' {
        $templates = @(
            [pscustomobject]@{
                Id               = 'invalid/id'
                DisplayName      = 'Bnk-Tier3-01'
                Version          = 1
                RoleCount        = 0
                ApplicationCount = 0
                TemplateManagementState = 'MalformedManagedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'bad/id'
                DisplayName      = 'Hand made'
                Version          = 1
                RoleCount        = 0
                ApplicationCount = 0
                TemplateManagementState = 'UnknownTemplateData'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
        )

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template $templates -Scope 'All' *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'FEHLERHAFTE DATEN'
        @($lines | Where-Object { $_ -like '*Bnk-Tier3-01 | Template-ID: invalid/id*' }).Count | Should -BeGreaterThan 0
        @($lines | Where-Object { $_ -like '*Hand made | Template-ID: bad/id*' }).Count | Should -BeGreaterThan 0
        @($lines | Where-Object { $_ -like '*Grund: Der Name entspricht der Konvention*' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -like '*Grund: Das Template liefert keine nutzbare Template-ID*' }).Count | Should -Be 1
    }

    It 'keeps the structured template objects unchanged after compact rendering' {
        $template = [pscustomobject]@{
            Id               = 'tpl-bnk-0'
            DisplayName      = 'Bnk-Tier0-01'
            Version          = 4
            RoleCount        = 2
            ApplicationCount = 1
            TemplateManagementState = 'ManagedTemplate'
            delegatedAdministrationRoleAssignments = @(
                [pscustomobject]@{ group = [pscustomobject]@{ id = 'g1' }; roleTemplates = @([pscustomobject]@{ id = 'r1' }) }
            )
            multiTenantApplicationsToProvision = @(
                [pscustomobject]@{ appId = 'app-1' }
            )
        }
        $before = $template | ConvertTo-Json -Depth 10 -Compress

        $null = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template @($template) *>&1

        ($template | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
    }

    It 'hides zero-value template error counters and keeps the total template count' {
        $templates = @(
            [pscustomobject]@{
                Id               = 'tpl-bnk-0'
                DisplayName      = 'Bnk-Tier0-01'
                Version          = 4
                RoleCount        = 4
                ApplicationCount = 1
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'tpl-lab'
                DisplayName      = 'LAB-DirectoryReaders'
                Version          = 1
                RoleCount        = 1
                ApplicationCount = 0
                TemplateManagementState = 'UntrackedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'default'
                DisplayName      = 'Default'
                Version          = 5
                RoleCount        = 1
                ApplicationCount = 0
                TemplateManagementState = 'DefaultTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
        )

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template $templates -Scope 'All' *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $counters = @(Get-CounterItem $lines)

        $counters | Should -Contain 'Templates: 3'
        $counters | Should -Contain 'Verwaltet: 1'
        $counters | Should -Contain 'Nicht nachverfolgt: 1'
        $counters | Should -Contain 'System: 1'
        @($counters | Where-Object { $_ -like 'Fehlerhafte Daten*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*MalformedManagedTemplate*' -or $_ -like '*UnknownTemplateData*' }).Count |
            Should -Be 0
    }

    It 'keeps nonzero malformed and unknown template counters visible' {
        $templates = @(
            [pscustomobject]@{
                Id               = 'tpl-bnk-0'
                DisplayName      = 'Bnk-Tier0-01'
                Version          = 4
                RoleCount        = 4
                ApplicationCount = 1
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'invalid/id'
                DisplayName      = 'Bnk-Tier9-01'
                Version          = 1
                RoleCount        = 0
                ApplicationCount = 0
                TemplateManagementState = 'MalformedManagedTemplate'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
            [pscustomobject]@{
                Id               = 'bad/id'
                DisplayName      = 'Hand made'
                Version          = 1
                RoleCount        = 0
                ApplicationCount = 0
                TemplateManagementState = 'UnknownTemplateData'
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision = @()
            }
        )

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template $templates -Scope 'All' *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $counters = @(Get-CounterItem $lines)

        $counters | Should -Contain 'Templates: 3'
        $counters | Should -Contain 'Verwaltet: 1'
        $counters | Should -Contain 'Fehlerhafte Daten, verwaltet: 1'
        $counters | Should -Contain 'Fehlerhafte Daten, unbekannt: 1'
        $lines | Should -Contain 'FEHLERHAFTE DATEN'
        @($lines | Where-Object { $_ -like '*Bnk-Tier9-01 | Template-ID: invalid/id*' }).Count | Should -BeGreaterThan 0
        @($lines | Where-Object { $_ -like '*Hand made | Template-ID: bad/id*' }).Count | Should -BeGreaterThan 0
    }

    It 'keeps the complete template statistics in the structured result while hiding zero counters' {
        $templates = @(
            [pscustomobject]@{
                Id               = 'tpl-bnk-0'
                DisplayName      = 'Bnk-Tier0-01'
                Version          = 4
                RoleCount        = 4
                ApplicationCount = 1
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g1' }; roleTemplates = @([pscustomobject]@{ id = 'r1' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g2' }; roleTemplates = @([pscustomobject]@{ id = 'r2' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g3' }; roleTemplates = @([pscustomobject]@{ id = 'r3' }) }
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g4' }; roleTemplates = @([pscustomobject]@{ id = 'r4' }) }
                )
                multiTenantApplicationsToProvision = @(
                    [pscustomobject]@{ appId = 'app-1' }
                )
            }
            [pscustomobject]@{
                Id               = 'default'
                DisplayName      = 'Default'
                Version          = 5
                RoleCount        = 1
                ApplicationCount = 0
                TemplateManagementState = 'DefaultTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g9' }; roleTemplates = @([pscustomobject]@{ id = 'r9' }) }
                )
                multiTenantApplicationsToProvision = @()
            }
        )
        $before = $templates | ConvertTo-Json -Depth 10 -Compress

        $captured = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template $templates -Scope 'All' *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        ($templates | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        @($lines | Where-Object { $_ -like '*Fehlerhafte Daten*' }).Count | Should -Be 0
        $lines | Should -Contain 'Bnk-Tier0-01 | v4 | Rollen: 4 | Apps: 1'
        $lines | Should -Contain 'Default | v5 | Rollen: 1 | Apps: 0'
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
        $lines | Should -Contain 'Master: master.example.com | Filter: Alle | Beziehungen: 2'
        $lines | Should -Contain 'Member: Alle konfigurierten Member'
        $lines | Should -Contain '[1] Bnk-Tier0-01 | v2 | active'
        $lines | Should -Contain 'ID: rel-active'
        $lines | Should -Contain "Member: Member002 | Tenant-ID: $($script:MemberId)"
        $lines | Should -Contain '[2] Nicht mehr vorhanden | v1 | terminated'
        $lines | Should -Contain 'ID: rel-terminated'
        @($lines | Where-Object { $_ -like 'Template-ID:*' -or $_ -like 'Erstellt:*' }).Count | Should -Be 0
        $memberLines | Should -Contain 'Member: Member002 | member.example.com'
        $memberLines | Should -Contain "Tenant-ID: $($script:MemberId)"
        $memberLines | Should -Contain 'Master: master.example.com | Filter: Aktiv | Beziehungen: 1'
        $emptyLines | Should -Contain 'Member: member.example.com'
        $emptyLines | Should -Contain "Tenant-ID: $($script:MemberId)"
        $emptyLines | Should -Contain 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
        ($active | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $originalActive
    }

    It 'groups normalized relationship inventory by configured Member order, then ambiguous and unconfigured tenants, and keeps counters equal to the printed rows' {
        $members = @(
            [pscustomobject]@{ Order = 1; MemberName = 'Member002'; MemberTenantFqdn = 'member2.example.com'; TenantPrimaryDomain = 'member2.example.com'; TenantId = 'id-2' }
            [pscustomobject]@{ Order = 2; MemberName = 'Member001'; MemberTenantFqdn = 'member1.example.com'; TenantPrimaryDomain = 'member1.example.com'; TenantId = 'id-1' }
        )
        $relationships = @(
            [pscustomobject]@{ RelationshipId = 'rel-2'; GovernedTenantId = 'id-2'; MemberTenantFqdn = 'member2.example.com'; PolicyTemplateDisplayName = 'Bnk-Tier1-01'; PolicyTemplateVersion = 1; PolicyTemplateId = 'tpl-1'; Status = 'active'; CreatedDateTime = [DateTime]::UtcNow }
            [pscustomobject]@{ RelationshipId = 'rel-1'; GovernedTenantId = 'id-1'; MemberTenantFqdn = 'member1.example.com'; PolicyTemplateDisplayName = 'Bnk-Tier0-01'; PolicyTemplateVersion = 4; PolicyTemplateId = 'tpl-0'; Status = 'futureStatus'; CreatedDateTime = [DateTime]::UtcNow }
            [pscustomobject]@{ RelationshipId = 'rel-0'; GovernedTenantId = 'id-2'; MemberTenantFqdn = 'member2.example.com'; PolicyTemplateDisplayName = 'Bnk-Tier0-01'; PolicyTemplateVersion = 4; PolicyTemplateId = 'tpl-0'; Status = 'terminated'; CreatedDateTime = [DateTime]::UtcNow }
            [pscustomobject]@{ RelationshipId = 'rel-zeta'; GovernedTenantId = 'id-9'; GovernedTenantName = 'Zeta'; MemberConfigurationState = 'Nicht konfiguriert'; PolicyTemplateDisplayName = 'Bnk-Tier1-01'; PolicyTemplateVersion = 2; PolicyTemplateId = 'tpl-1'; Status = 'active'; CreatedDateTime = [DateTime]::UtcNow }
            [pscustomobject]@{ RelationshipId = 'rel-alpha-2'; GovernedTenantId = 'id-8'; GovernedTenantName = 'Alpha'; MemberConfigurationState = 'Nicht konfiguriert'; PolicyTemplateDisplayName = 'Nicht verfügbar'; PolicyTemplateVersion = 1; PolicyTemplateId = 'tpl-gone'; Status = 'active'; CreatedDateTime = [DateTime]::UtcNow }
            [pscustomobject]@{ RelationshipId = 'rel-alpha-1'; GovernedTenantId = 'id-8'; GovernedTenantName = 'Alpha'; MemberConfigurationState = 'Nicht konfiguriert'; PolicyTemplateDisplayName = 'Bnk-Tier1-01'; PolicyTemplateVersion = 2; PolicyTemplateId = 'tpl-1'; Status = 'active'; CreatedDateTime = [DateTime]::UtcNow }
            [pscustomobject]@{ RelationshipId = 'rel-twice'; GovernedTenantId = 'id-7'; GovernedTenantName = 'Twice'; MemberName = 'Twice'; MemberTenantFqdn = 'twice.example.com'; MemberConfigurationState = 'Mehrdeutig'; PolicyTemplateDisplayName = 'Bnk-Tier1-01'; PolicyTemplateVersion = 2; PolicyTemplateId = 'tpl-1'; Status = 'active'; CreatedDateTime = [DateTime]::UtcNow }
        )
        $inventoryParameters = @{
            Member             = $members
            RelationshipStatus = 'All'
            Relationship       = $relationships
        }

        $captured = Write-GovernanceRelationshipInventory @inventoryParameters *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $numberedRows = @($lines | Where-Object { $_ -match '^\[\d+\.\d+\] ' })

        $lines | Should -Contain 'GOVERNANCE-BEZIEHUNGEN'
        $lines | Should -Contain 'Umfang: Alle Beziehungen im Master | Filter: Alle'
        $lines | Should -Contain 'Beziehungen: 7 | Konfiguriert: 3 | Nicht konfiguriert: 3 | Mehrdeutig: 1'
        $lines | Should -Contain '[1] Member002 | member2.example.com'
        $lines | Should -Contain 'Tenant-ID: id-2'
        $lines | Should -Contain 'Status: Konfiguriert | Beziehungen: 2'
        $lines | Should -Contain '[2] Member001 | member1.example.com'
        $lines | Should -Contain 'MEHRDEUTIGE KONFIGURATION'
        $lines | Should -Contain 'NICHT KONFIGURIERTE TENANTS'
        $lines | Should -Contain '[1] Alpha | id-8'
        $lines | Should -Contain '[2] Zeta | id-9'
        $firstMember = [array]::IndexOf($lines, '[1] Member002 | member2.example.com')
        $secondMember = [array]::IndexOf($lines, '[2] Member001 | member1.example.com')
        $ambiguousSection = [array]::IndexOf($lines, 'MEHRDEUTIGE KONFIGURATION')
        $unconfiguredSection = [array]::IndexOf($lines, 'NICHT KONFIGURIERTE TENANTS')
        $alpha = [array]::IndexOf($lines, '[1] Alpha | id-8')
        $zeta = [array]::IndexOf($lines, '[2] Zeta | id-9')
        $indexOfLike = {
            param([string] $Pattern)

            for ($position = 0; $position -lt $lines.Count; $position++) {
                if ($lines[$position] -like $Pattern) {
                    return $position
                }
            }

            return -1
        }
        $tier0 = & $indexOfLike '[[]1.1] Bnk-Tier0-01 | v4 | terminated | *'
        $tier1 = & $indexOfLike '[[]1.2] Bnk-Tier1-01 | v1 | active | *'

        $firstMember | Should -BeLessThan $secondMember
        $secondMember | Should -BeLessThan $ambiguousSection
        $ambiguousSection | Should -BeLessThan $unconfiguredSection
        $unconfiguredSection | Should -BeLessThan $alpha
        $alpha | Should -BeLessThan $zeta
        $tier0 | Should -BeLessThan $tier1
        (& $indexOfLike '[[]2.1] Bnk-Tier0-01 | v4 | futureStatus | *') | Should -BeGreaterThan -1
        (& $indexOfLike '[[]1.1] Bnk-Tier1-01 | v2 | active | *') | Should -BeGreaterThan -1
        $numberedRows.Count | Should -Be 7
        @($lines | Where-Object { $_ -like 'ID: rel-*' }).Count | Should -Be 7
    }

    It 'prints the Member identity once per Member and never repeats Member metadata per relationship' {
        $member = [pscustomobject]@{ Order = 1; MemberName = 'Member001'; MemberTenantFqdn = 'member1.example.com'; TenantPrimaryDomain = 'member1.example.com'; TenantId = 'id-1' }
        $relationships = @(
            [pscustomobject]@{ RelationshipId = 'rel-1'; GovernedTenantId = 'id-1'; MemberName = 'Member001'; MemberTenantFqdn = 'member1.example.com'; MemberConfigurationState = 'Konfiguriert'; PolicyTemplateDisplayName = 'Bnk-Tier0-01'; PolicyTemplateVersion = 1; Status = 'active' }
            [pscustomobject]@{ RelationshipId = 'rel-2'; GovernedTenantId = 'id-2'; MemberName = 'Other'; GovernedTenantName = 'Other'; MemberConfigurationState = 'Nicht konfiguriert'; PolicyTemplateDisplayName = 'Bnk-Tier0-01'; PolicyTemplateVersion = 1; Status = 'active' }
        )

        $captured = Write-GovernanceRelationshipInventory -Member @($member) -Relationship $relationships *>&1
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        @($lines | Where-Object { $_ -like '*member1.example.com*' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -like 'FQDN:*' -or $_ -like 'Member:*' -or $_ -like 'MemberName:*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like 'GovernedTenantId:*' -or $_ -like 'Governed-Tenant-ID:*' -or $_ -like 'TenantName:*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like 'Konfiguration:*' -or $_ -like 'Tenant-Name:*' }).Count | Should -Be 0
        $lines | Should -Contain '[1] Member001 | member1.example.com'
        $lines | Should -Contain '[1] Other | id-2'
        @($lines | Where-Object { $_ -like 'ID: rel-*' }).Count | Should -Be 2
    }

    It 'moves routine relationship metadata to the operational detail lines' {
        $member = [pscustomobject]@{ Order = 1; MemberName = 'Member001'; MemberTenantFqdn = 'member1.example.com'; TenantPrimaryDomain = 'member1.example.com'; TenantId = 'id-1' }
        $relationships = @(
            [pscustomobject]@{ RelationshipId = 'rel-1'; GovernedTenantId = 'id-1'; GoverningTenantId = 'id-master'; GovernedTenantName = 'Member001'; MemberName = 'Member001'; MemberTenantFqdn = 'member1.example.com'; MemberConfigurationState = 'Konfiguriert'; PolicyTemplateDisplayName = 'Bnk-Tier0-01'; PolicyTemplateVersion = 1; PolicyTemplateId = 'tpl-0'; TemplateExists = $true; TemplateManagementState = 'ManagedTemplate'; Status = 'active'; CreatedType = 'approvedByAdmin'; CreatedDateTime = [DateTime]::UtcNow; IsSystemRelationship = $false }
        )
        $previous = $script:DiagnosticOutput

        try {
            $script:DiagnosticOutput = $false
            $script:ConsoleLastLineKind = 'Text'
            $normal = @((Get-CapturedConsoleLines -Output (Write-GovernanceRelationshipInventory -Member @($member) -Relationship $relationships *>&1)) | ForEach-Object { $_.Trim() })
            $script:DiagnosticOutput = $true
            $script:ConsoleLastLineKind = 'Text'
            $diagnostic = @((Get-CapturedConsoleLines -Output (Write-GovernanceRelationshipInventory -Member @($member) -Relationship $relationships *>&1)) | ForEach-Object { $_.Trim() })
        }
        finally {
            $script:DiagnosticOutput = $previous
        }

        $normal | Should -Contain '[1.1] Bnk-Tier0-01 | v1 | active | Managed'
        $normal | Should -Contain 'ID: rel-1'
        @($normal | Where-Object { $_ -like 'Template-ID:*' -or $_ -like 'Governed-Tenant-ID:*' -or $_ -like 'Governing-Tenant-ID:*' -or $_ -like 'CreatedType:*' }).Count | Should -Be 0
        # Fachliche Metadaten sind keine technische Ausführungsspur und erscheinen auch mit -Diagnostic nicht.
        $diagnostic | Should -Contain '[1.1] Bnk-Tier0-01 | v1 | active | Managed'
        @($diagnostic | Where-Object { $_ -like 'Template-ID:*' -or $_ -like 'Governed-Tenant-ID:*' -or $_ -like 'Governing-Tenant-ID:*' -or $_ -like 'CreatedType:*' }).Count | Should -Be 0
        @($diagnostic | Where-Object { $_ -like 'Graph (weitere Felder): *' }).Count | Should -Be 0
    }

    It 'renders exact single-Member and all-Member zero-result inventory messages' {
        $member = [pscustomobject]@{
            Order = 1
            MemberName = 'Member001'
            MemberTenantFqdn = 'member1.example.com'
            TenantPrimaryDomain = 'member1.example.com'
            TenantId = 'id-1'
        }
        $single = @(
            Write-GovernanceRelationshipInventory `
                -Member @($member) `
                -SelectedMember $member `
                -RelationshipStatus 'Terminated' `
                -Relationship @() *>&1
        )
        $all = @(
            Write-GovernanceRelationshipInventory `
                -Member @($member) `
                -RelationshipStatus 'Active' `
                -Relationship @() *>&1
        )
        $singleLines = @((Get-CapturedConsoleLines -Output $single) | ForEach-Object { $_.Trim() })
        $allLines = @((Get-CapturedConsoleLines -Output $all) | ForEach-Object { $_.Trim() })

        $singleLines | Should -Contain '[1] Member001 | member1.example.com'
        $singleLines | Should -Contain 'Tenant-ID: id-1'
        $singleLines | Should -Contain 'Für diesen Member entsprechen keine Governance-Beziehungen dem ausgewählten Filter.'
        $allLines | Should -Contain 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
    }

    It 'preserves a malformed or future relationship as normalized inventory instead of throwing' {
        $raw = [pscustomobject]@{
            id                 = 'rel-future'
            governingTenantId  = $script:MasterId
            governedTenantId   = 'tenant-without-config-metadata'
            status             = 'futureStatus'
            policySnapshot     = [pscustomobject]@{
                policyId = ''
                version  = 'not-a-version'
            }
            futureGraphField = 'preserved'
        }

        $item = ConvertTo-GovernanceRelationshipInventoryObject `
            -Relationship $raw `
            -TemplateDisplayName @{}

        $item.RelationshipId | Should -BeExactly 'rel-future'
        $item.Status | Should -BeExactly 'futureStatus'
        $item.PolicyTemplateId | Should -BeNullOrEmpty
        $item.PolicyTemplateVersion | Should -BeNullOrEmpty
        $item.PolicyTemplateDisplayName | Should -BeExactly 'Nicht verfügbar'
        @($item.DelegatedRoleSnapshot).Count | Should -Be 0
        @($item.ApplicationSnapshot).Count | Should -Be 0
        [object]::ReferenceEquals($item.OriginalObject, $raw) | Should -BeTrue
        $item.OriginalObject.futureGraphField | Should -BeExactly 'preserved'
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
                if ($lines[$index] -eq '[1] Member onboarden') {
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

    It 'does not re-emit raw legacy business objects for planned interactive option <_>' -ForEach @('7') {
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
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 1 -Exactly -ParameterFilter {
            $Selection -eq 'Q'
        }
    }

    It 'does not render a legacy business summary for planned visible option <Choice>' -ForEach @(
        @{ Choice = '7' }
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
        $ui = New-FakeHostUi -Answers @($Choice, 'H', 'Q')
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

        $script:CompletionSequence.ToArray() | Should -Be @()
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke Write-GovernanceComparisonSummary -Times 0 -Exactly
        Should -Invoke Write-GovernanceRequestCreationSummary -Times 0 -Exactly
        Should -Invoke Write-GovernanceRequestAcceptanceSummary -Times 0 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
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
        @($consoleLines | Where-Object { $_ -like '*Auswahl:*' }).Count | Should -Be 1
        ($consoleLines -join "`n") | Should -Not -Match 'Auswahl eingeben \(1-11 oder Q\)'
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

        @($lines | Where-Object { $_ -like '*Auswahl:*' }).Count | Should -Be 2
        @($lines | Where-Object { $_ -like '*Bitte eine gültige Menüoption eingeben.*' }).Count | Should -Be 1
        $ui.ReadCount | Should -Be 2
        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'rejects hidden legacy number 8 in the visible menu and keeps reading' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitScript {}
        $ui = New-FakeHostUi -Answers @('8', 'Q')

        $captured = @(
            Start-GovernanceToolkitSession `
                -MasterFqdn 'master.example.com' `
                -ConfigPath 'C:\Config\governanceRelationships.json' `
                -RoleActivationDurationHours 2 `
                -DurationWasSupplied `
                -CommonOptions $script:CommonOpts `
                -HostUi $ui *>&1
        )
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        @($lines | Where-Object { $_ -like '*Bitte eine gültige Menüoption eingeben.*' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -like '*Auswahl:*' }).Count | Should -Be 2
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        $ui.ReadCount | Should -Be 2
    }

    It 'retains each legacy direct Action [1] through [11] and its expected script: <Choice>' -ForEach @(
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
            MemberFqdn           = if ($Choice -eq '2') { @() } else { @('member1.example.com') }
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

        if ($Choice -eq '2') {
            $script:CapturedCall.Parameters.ContainsKey('TemplateScope') | Should -BeFalse
        }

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
            $script:CapturedCall.Parameters['LegacyCandidateTermination'] | Should -BeTrue
        }
        else {
            $script:CapturedCall.Parameters.ContainsKey('LegacyCandidateTermination') | Should -BeFalse
        }
        if ($Choice -eq '11') {
            $script:CapturedCall.Parameters.ContainsKey('GovernedTenantFqdn') | Should -BeFalse
            $script:CapturedCall.Parameters['ConfigurationPath'] | Should -BeExactly 'C:\Config\governanceRelationships.json'
        }
    }

    It 'keeps direct -Action <_> on the legacy dispatcher outside the visible menu' -ForEach @(
        '3'
        '4'
        '5'
        '6'
        '7'
        '8'
        '9'
        '10'
        '11'
    ) {
        $legacyAction = $_
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceToolkitSelection {
            [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $true
                Output    = @([pscustomobject]@{ LegacyAction = $Selection })
            }
        }
        $ui = New-FakeHostUi
        $parameters = @{
            InitialAction              = $legacyAction
            MasterFqdn                 = 'master.example.com'
            ConfigPath                 = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied        = $true
            CommonOptions              = $script:CommonOpts
            HostUi                     = $ui
        }

        $output = @(Start-GovernanceToolkitSession @parameters)

        @($output)[0].LegacyAction | Should -BeExactly $legacyAction
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 1 -Exactly -ParameterFilter {
            $Selection -eq $legacyAction
        }
        Should -Invoke Show-GovernanceToolkitMenu -Times 0 -Exactly
        $ui.ReadCount | Should -Be 0
    }

    It 'routes only visible active option <Choice> through the existing dispatcher' -ForEach @(
        @{ Choice = '1' }
        @{ Choice = '2' }
    ) {
        $activeChoice = $Choice
        Mock Invoke-GovernanceToolkitSelection {
            [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $true
                Output    = @([pscustomobject]@{ Routed = $Selection })
            }
        }
        $ui = New-FakeHostUi

        $outcome = Invoke-GovernanceInteractiveMenuSelection `
            -Selection $activeChoice `
            -MasterFqdn 'master.example.com' `
            -CommonOptions $script:CommonOpts `
            -HostUi $ui

        $outcome.Completed | Should -BeTrue
        @($outcome.Output)[0].Routed | Should -BeExactly $activeChoice
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 1 -Exactly -ParameterFilter {
            $Selection -eq $activeChoice
        }
        $ui.ReadCount | Should -Be 0
    }

    It 'requests the complete template inventory only for the visible interactive option 2' {
        Mock Invoke-GovernanceToolkitSelection {
            [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $true; Output = @() }
        }

        $selectionParameters = @{
            Selection     = '2'
            MasterFqdn    = 'master.example.com'
            CommonOptions = $script:CommonOpts
            HostUi        = (New-FakeHostUi)
        }
        $null = Invoke-GovernanceInteractiveMenuSelection @selectionParameters

        Should -Invoke Invoke-GovernanceToolkitSelection -Times 1 -Exactly -ParameterFilter {
            $Selection -eq '2' -and $TemplateScope -eq 'All'
        }
    }

    It 'forwards -TemplateScope All to the template script only when requested and keeps -Action 2 managed-only' {
        $script:TemplateCalls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-GovernanceToolkitScript {
            $script:TemplateCalls.Add($Parameters)
            @()
        }
        $common = $script:CommonOpts.Clone()

        $null = Invoke-GovernanceToolkitSelection -Selection '2' -MasterFqdn 'master.example.com' -CommonOptions $common
        $null = Invoke-GovernanceToolkitSelection -Selection '2' -MasterFqdn 'master.example.com' -TemplateScope 'All' -CommonOptions $common

        $script:TemplateCalls.Count | Should -Be 2
        $script:TemplateCalls[0].ContainsKey('TemplateScope') | Should -BeFalse
        $script:TemplateCalls[1]['TemplateScope'] | Should -BeExactly 'All'
    }

    It 'routes visible active option 3 through the dedicated inventory handler and never the legacy dispatcher' {
        Mock Invoke-GovernanceRelationshipInventoryMenuOperation {
            [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $true
                Planned   = $false
                Output    = @([pscustomobject]@{ RelationshipId = 'rel-1' })
            }
        }
        Mock Invoke-GovernanceToolkitSelection {}

        $outcome = Invoke-GovernanceInteractiveMenuSelection `
            -Selection '3' `
            -MasterFqdn 'master.example.com' `
            -CommonOptions $script:CommonOpts `
            -HostUi (New-FakeHostUi)

        $outcome.Completed | Should -BeTrue
        @($outcome.Output)[0].RelationshipId | Should -BeExactly 'rel-1'
        Should -Invoke Invoke-GovernanceRelationshipInventoryMenuOperation -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 0 -Exactly
    }

    It 'maps visible option 3 default scope to all Master relationships without Member authentication' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $members = @(
            [pscustomobject]@{ Order = 1; MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantPrimaryDomain = 'member1.example.com'; TenantId = 'id-1'; Group = 'tenantGroupBank'; Prefix = 'Bnk' }
            [pscustomobject]@{ Order = 2; MemberName = 'Member 2'; MemberTenantFqdn = 'member2.example.com'; TenantPrimaryDomain = 'member2.example.com'; TenantId = 'id-2'; Group = 'tenantGroupInhouse'; Prefix = 'Atr' }
            [pscustomobject]@{ Order = 3; MemberName = 'Member 3'; MemberTenantFqdn = 'member3.example.com'; TenantPrimaryDomain = 'member3.example.com'; TenantId = 'id-3'; Group = 'tenantGroupResource'; Prefix = 'Rss' }
        )
        $script:RelationshipCall = $null
        Mock Get-GovernanceConfiguredMemberMetadata { $members }
        Mock Invoke-GovernanceToolkitScript {
            $script:RelationshipCall = $Parameters
            @([pscustomobject]@{ GovernedTenantId = 'id-1'; RelationshipId = 'rel-1'; Status = 'active' })
        }
        Mock Connect-GovernanceTenant {}
        Mock Invoke-Graph {}
        Mock Invoke-GovernanceToolkitSelection {}
        $ui = New-FakeHostUi -Answers @('', '')

        $outcome = Invoke-GovernanceRelationshipInventoryMenuOperation `
            -Selection '3' `
            -MasterFqdn 'master.example.com' `
            -ConfigPath $script:FakeStartupContext.ConfigurationPath `
            -CommonOptions $script:CommonOpts `
            -HostUi $ui

        $outcome.Completed | Should -BeTrue
                $outcome.CompletionScope | Should -BeExactly 'Alle Beziehungen im Master'
        $outcome.CompletionStatus | Should -BeExactly 'Aktiv'
        $outcome.ConfiguredMemberCount | Should -Be 3
        $outcome.MembersWithRelationships | Should -Be 1
        $script:RelationshipCall.ContainsKey('GovernedTenantFqdn') | Should -BeFalse
        $script:RelationshipCall.ContainsKey('PromptForMember') | Should -BeFalse
                $script:RelationshipCall['RelationshipScope'] | Should -BeExactly 'AllInMaster'
        $script:RelationshipCall['InventoryContract'] | Should -BeTrue
        $script:RelationshipCall['RelationshipStatus'] | Should -BeExactly 'Active'
        $script:RelationshipCall['ConfigurationPath'] | Should -BeExactly $script:FakeStartupContext.ConfigurationPath
        $script:RelationshipCall['RoleActivationTicketNumber'] | Should -BeExactly 'INC-42'
        $ui.ReadCount | Should -Be 2
        Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 0 -Exactly
        Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'maps visible option 3 single-Member scope to one scalar FQDN and the All filter' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $members = @(
            [pscustomobject]@{ Order = 1; MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantPrimaryDomain = 'member1.example.com'; TenantId = 'id-1' }
            [pscustomobject]@{ Order = 2; MemberName = 'Member 2'; MemberTenantFqdn = 'member2.example.com'; TenantPrimaryDomain = 'member2.example.com'; TenantId = 'id-2' }
            [pscustomobject]@{ Order = 3; MemberName = 'Member 3'; MemberTenantFqdn = 'member3.example.com'; TenantPrimaryDomain = 'member3.example.com'; TenantId = 'id-3' }
        )
        $script:RelationshipCall = $null
        Mock Get-GovernanceConfiguredMemberMetadata { $members }
        Mock Invoke-GovernanceToolkitScript {
            $script:RelationshipCall = $Parameters
            @()
        }
        Mock Connect-GovernanceTenant {}
        Mock Invoke-Graph {}
        $ui = New-FakeHostUi -Answers @('3', '2', '3')

        $outcome = Invoke-GovernanceRelationshipInventoryMenuOperation `
            -Selection '3' `
            -MasterFqdn 'master.example.com' `
            -ConfigPath $script:FakeStartupContext.ConfigurationPath `
            -CommonOptions $script:CommonOpts `
            -HostUi $ui

        $outcome.Completed | Should -BeTrue
        $outcome.CompletionScope | Should -BeExactly 'Member 2'
        $outcome.CompletionStatus | Should -BeExactly 'Alle'
        $script:RelationshipCall['GovernedTenantFqdn'] | Should -BeExactly 'member2.example.com'
        $script:RelationshipCall['GovernedTenantFqdn'] | Should -BeOfType [string]
        $script:RelationshipCall['RelationshipScope'] | Should -BeExactly 'OneMember'
        $script:RelationshipCall['InventoryContract'] | Should -BeTrue
        $script:RelationshipCall['RelationshipStatus'] | Should -BeExactly 'All'
        $ui.ReadCount | Should -Be 3
        Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'returns from visible option 3 before invoking the relationship script on H' -ForEach @(
        @{ Answers = @('H'); Label = 'scope' }
        @{ Answers = @('3', 'H', 'H'); Label = 'Member back to scope and scope exit' }
        @{ Answers = @('1', 'H'); Label = 'filter' }
    ) {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        Mock Get-GovernanceConfiguredMemberMetadata {
            @([pscustomobject]@{
                    Order = 1
                    MemberName = 'Member 1'
                    MemberTenantFqdn = 'member1.example.com'
                    TenantPrimaryDomain = 'member1.example.com'
                    TenantId = 'id-1'
                })
        }
        Mock Invoke-GovernanceToolkitScript {}
        Mock Invoke-Graph {}
        $ui = New-FakeHostUi -Answers $Answers

        $outcome = Invoke-GovernanceRelationshipInventoryMenuOperation `
            -Selection '3' `
            -MasterFqdn 'master.example.com' `
            -ConfigPath $script:FakeStartupContext.ConfigurationPath `
            -CommonOptions $script:CommonOpts `
            -HostUi $ui

        $outcome.Completed | Should -BeFalse
        @($outcome.Output).Count | Should -Be 0
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'shows visible planned option <_> without dispatch, authentication, Graph or business output' -ForEach @(
        '7'
    ) {
        Mock Invoke-GovernanceToolkitSelection {}
        Mock Invoke-GovernanceToolkitScript {}
        Mock Connect-GovernanceTenant {}
        Mock Invoke-Graph {}
        $ui = New-FakeHostUi -Answers @('h')

        $outcome = Invoke-GovernanceInteractiveMenuSelection `
            -Selection $_ `
            -MasterFqdn 'master.example.com' `
            -MemberFqdn @('member1.example.com') `
            -CommonOptions $script:CommonOpts `
            -HostUi $ui

        $outcome.Quit | Should -BeFalse
        $outcome.Handled | Should -BeTrue
        $outcome.Completed | Should -BeFalse
        $outcome.Planned | Should -BeTrue
        @($outcome.Output).Count | Should -Be 0
        $ui.ReadCount | Should -Be 1
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 0 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'rejects ambiguous option 2 filters before invoking a focused script' {
        Mock Invoke-GovernanceToolkitScript {}

        {
            Invoke-GovernanceToolkitSelection -Selection '2' -MasterFqdn 'master.example.com' `
                -MemberFqdn @('member1.example.com') -TemplatePrefix 'Bnk' `
                -CommonOptions $script:CommonOpts
        } | Should -Throw -ExpectedMessage '*Prefix*GovernedTenantFqdn*gemeinsam*'

        {
            Invoke-GovernanceToolkitSelection -Selection '2' -MasterFqdn 'master.example.com' `
                -MemberFqdn @('member1.example.com', 'member2.example.com') `
                -CommonOptions $script:CommonOpts
        } | Should -Throw -ExpectedMessage '*höchstens einen Member-FQDN*'

        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'connects the completion block to available interactive operation <_>' -ForEach @('1', '2') {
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
                Output    = @([pscustomobject]@{ Marker = 'structured-result' })
            }
        }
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
            [int] $ResultCount -eq 1
        }

        if ($choice -eq '1') {
            Should -Invoke Show-GovernanceOperationCompletion -Times 1 -Exactly -ParameterFilter {
                @($Summary | Where-Object { $_.Label -eq 'Member geprüft' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Member onboardet' }).Count -eq 1 -and
                @($Summary | Where-Object { $_.Label -eq 'Fehlgeschlagen' }).Count -eq 1
            }
        }
    }

    It 'completes visible option 3 with relationship-specific scope, filter and count labels' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Get-GovernanceConfiguredMemberMetadata {
            @(
                [pscustomobject]@{ Order = 1; MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantPrimaryDomain = 'member1.example.com'; TenantId = 'id-1' }
                [pscustomobject]@{ Order = 2; MemberName = 'Member 2'; MemberTenantFqdn = 'member2.example.com'; TenantPrimaryDomain = 'member2.example.com'; TenantId = 'id-2' }
                [pscustomobject]@{ Order = 3; MemberName = 'Member 3'; MemberTenantFqdn = 'member3.example.com'; TenantPrimaryDomain = 'member3.example.com'; TenantId = 'id-3' }
            )
        }
        Mock Invoke-GovernanceToolkitScript {
            @(
                [pscustomobject]@{ RelationshipId = 'rel-1'; GovernedTenantId = 'id-1'; Status = 'active' }
                [pscustomobject]@{ RelationshipId = 'rel-2'; GovernedTenantId = 'id-2'; Status = 'active' }
            )
        }
        $ui = New-FakeHostUi -Answers @('3', '', '', 'H', 'Q')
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
        $joined = $lines -join [Environment]::NewLine

        $joined | Should -Match 'Vorgang:.*Governance-Beziehungen anzeigen'
        $joined | Should -Match 'Ergebnis:.*Erfolgreich'
        $joined | Should -Match 'Beziehungen gefunden: 2'
        $joined | Should -Match 'Konfigurierte Tenants: 2'
        $joined | Should -Not -Match 'Member-Umfang:'
        $joined | Should -Not -Match 'Statusfilter:'
        $joined | Should -Not -Match 'Angezeigte Ergebnisse:'
        $lines | Should -Contain 'HAUPTMENÜ'
        @($captured | Where-Object { $null -ne $_.PSObject.Properties['RelationshipId'] }).Count |
            Should -Be 0
        Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
    }

    It 'completes visible option 4 with assessment scope and onboarding-aware count labels' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceComparisonMenuOperation {
            [pscustomobject]@{
                Quit                      = $false
                Handled                   = $true
                Completed                 = $true
                Planned                   = $false
                Output                    = @(
                    [pscustomobject]@{ AssessmentState = 'Maintenance'; Marker = 'assessment-result' }
                    [pscustomobject]@{ AssessmentState = 'PendingOnboarding'; Marker = 'assessment-result' }
                )
                CompletionScope           = 'Alle konfigurierten Member'
                ProcessedMembers          = 2
                ActionableMembers         = 1
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers  = 1
                FailedMembers             = 0
            }
        }
        $ui = New-FakeHostUi -Answers @('4', 'H', 'Q')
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
        $joined = $lines -join [Environment]::NewLine

        $joined | Should -Match 'Vorgang:.*Governance-Beziehungen vergleichen'
        $joined | Should -Match 'Ergebnis:.*Genehmigung ausstehend'
        $joined | Should -Match 'Member geprüft:.*2'
        $joined | Should -Not -Match 'Member mit Handlungsbedarf:'
        $joined | Should -Not -Match 'Onboarding ausstehend:'
        $joined | Should -Not -Match 'Onboarding erforderlich:'
        $joined | Should -Not -Match 'Fehlgeschlagene Member:'
        $lines | Should -Contain 'HAUPTMENÜ'
        @($captured | Where-Object { $null -ne $_.PSObject.Properties['Marker'] }).Count |
            Should -Be 0
        Should -Invoke Invoke-GovernanceComparisonMenuOperation -Times 1 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
    }

    It 'completes visible option 5 with update-specific count labels and no raw output' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceUpdateMenuOperation {
            [pscustomobject]@{
                Quit                     = $false
                Handled                  = $true
                Completed                = $true
                Planned                  = $false
                Output                   = @(
                    [pscustomobject]@{ Status = 'Updated'; Marker = 'update-result' }
                    [pscustomobject]@{ Status = 'PendingApproval'; Marker = 'update-result' }
                )
                CompletionScope          = 'Alle betroffenen Member'
                ProcessedMembers         = 5
                UpdatedMembers           = 1
                CurrentMembers           = 1
                PartiallyUpdatedMembers  = 0
                PendingApprovalMembers   = 1
                SkippedMembers           = 1
                BlockedMembers           = 0
                BlockedItems             = 1
                ExcludedItems            = 1
                FailedMembers            = 0
                RequestsStillPending     = 1
            }
        }
        $ui = New-FakeHostUi -Answers @('5', 'H', 'Q')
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
        $joined = $lines -join [Environment]::NewLine

        $joined | Should -Match 'Vorgang:.*Governance-Beziehungen aktualisieren'
        $joined | Should -Match 'Ergebnis:.*Teilweise erfolgreich'
        $joined | Should -Match 'Member geprüft:.*5'
        $joined | Should -Match 'Member aktualisiert:.*1'
        $joined | Should -Match 'Bereits aktuell:.*1'
        $joined | Should -Match 'Offene Requests:.*1'
        $joined | Should -Match 'Blockierte Elemente:.*1'
        $joined | Should -Match 'Ausgeschlossene Elemente:.*1'
        $joined | Should -Not -Match 'Member-Umfang:'
        $joined | Should -Not -Match 'Blockierte Member:'
        $joined | Should -Not -Match 'Weiterhin ausstehend:'
        @($lines | Where-Object { $_ -match '^Blockiert:' }).Count | Should -Be 0
        $lines | Should -Contain 'HAUPTMENÜ'
        @($captured | Where-Object { $null -ne $_.PSObject.Properties['Marker'] }).Count |
            Should -Be 0
        Should -Invoke Invoke-GovernanceUpdateMenuOperation -Times 1 -Exactly
    }

    It 'completes visible option 6 with cleanup-specific count labels and never the historical request labels' {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceCleanupMenuOperation {
            [pscustomobject]@{
                Quit                    = $false
                Handled                 = $true
                Completed               = $true
                Planned                 = $false
                Output                  = @([pscustomobject]@{ Status = 'Terminated'; Marker = 'cleanup-result' })
                CompletionScope         = 'Member001'
                ProcessedMembers        = 1
                CleanedMembers          = 1
                PartiallyCleanedMembers = 0
                TerminatedRelationships = 1
                DeclinedCandidates      = 0
                BlockedItems            = 2
                StateChangedCandidates  = 0
                UnverifiedTerminations  = 0
                FailedCandidates        = 0
                NotAttemptedCandidates  = 0
            }
        }
        $ui = New-FakeHostUi -Answers @('6', 'H', 'Q')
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
        $joined = $lines -join [Environment]::NewLine

        $joined | Should -Match 'Vorgang:.*Bereinigungskandidaten beenden'
        $joined | Should -Match 'Ergebnis:.*Teilweise erfolgreich'
        $joined | Should -Match 'Member geprüft:\s+1'
        $joined | Should -Match 'Member bereinigt:\s+1'
        $joined | Should -Match 'Beziehungen beendet:\s+1'
        $joined | Should -Match 'Blockierte Elemente:\s+2'
        $joined | Should -Not -Match 'Member-Umfang:'
        $joined | Should -Not -Match 'Teilweise bereinigt:'
        $joined | Should -Not -Match 'Abgelehnte Kandidaten:'
        $joined | Should -Not -Match 'Status geändert:'
        $joined | Should -Not -Match 'Unverifizierte Beendigungen:'
        $joined | Should -Not -Match 'Fehlgeschlagene Kandidaten:'
        $joined | Should -Not -Match 'Nicht versucht:'
        $joined | Should -Not -Match 'Governance-Requests anlegen'
        $joined | Should -Not -Match 'Requests erstellt'
        $lines | Should -Contain 'HAUPTMENÜ'
        @($captured | Where-Object { $null -ne $_.PSObject.Properties['Marker'] }).Count |
            Should -Be 0
        Should -Invoke Invoke-GovernanceCleanupMenuOperation -Times 1 -Exactly
    }

    It 'keeps visible planned operation <_> no-action through the interactive menu loop' -ForEach @(
        '7'
    ) {
        Mock Initialize-GovernanceToolkitContext { $script:FakeStartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Show-GovernanceOperationCompletion {}
        Mock Invoke-GovernanceToolkitScript {}
        Mock Connect-GovernanceTenant {}
        Mock Invoke-Graph {}
        Mock Invoke-GovernanceToolkitSelection {
            if ($Selection -ne 'Q') {
                throw "Planned visible operation unexpectedly reached legacy selection $Selection"
            }

            [pscustomobject]@{
                Quit      = $true
                Handled   = $true
                Completed = $false
                Output    = @()
            }
        }
        $ui = New-FakeHostUi -Answers @($_, 'H', 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            MemberFqdn                  = @('member1.example.com')
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:CommonOpts
            HostUi                      = $ui
        }

        $captured = @(Start-GovernanceToolkitSession @parameters *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'FUNKTION IN VORBEREITUNG'
        $lines | Should -Contain 'Es wurden keine Änderungen in Microsoft Entra vorgenommen.'
        $lines | Should -Contain 'HAUPTMENÜ'
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 1 -Exactly -ParameterFilter {
            $Selection -eq 'Q'
        }
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
        Should -Invoke Invoke-Graph -Times 0 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
        @($captured | Where-Object {
                $null -ne $_.PSObject.Properties['Member'] -or
                $null -ne $_.PSObject.Properties['MemberTenantFqdn'] -or
                $null -ne $_.PSObject.Properties['Marker'] -or
                $null -ne $_.PSObject.Properties['Status']
            }).Count | Should -Be 0
        $ui.ReadCount | Should -Be 3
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

    It 'keeps a completed Member Onboarded when the next Member ends in RolePropagationPending' {
        $script:OnboardingMemberResults = @{
            'member1.example.com' = 'Onboarded'
            'member2.example.com' = 'PendingOnboarding'
        }
        Mock Invoke-GovernanceToolkitScript {
            $member = [string] $Parameters.GovernedTenantFqdn
            New-GovernanceOnboardingResult -MemberName $member -MemberTenantFqdn $member -Status $script:OnboardingMemberResults[$member] -Reason $(if ($member -eq 'member2.example.com') { 'RolePropagationPending' } else { '' })
        }

        $results = @(
            Invoke-GovernanceToolkitMemberScript -ScriptName 'Invoke-GovernanceTenantOnboarding.ps1' -SelectedMember @('member1.example.com', 'member2.example.com') -Parameters @{ GoverningTenantFqdn = 'master.example.com' } -SupportsStateChange -MemberSessionRequired -HostUi (New-FakeHostUi)
        )

        @($results | Where-Object { $_.Status -eq 'Onboarded' -and $_.MemberTenantFqdn -eq 'member1.example.com' }).Count |
            Should -Be 1
        @($results | Where-Object {
                $_.Status -eq 'PendingOnboarding' -and
                $_.MemberTenantFqdn -eq 'member2.example.com' -and
                $_.Reason -eq 'RolePropagationPending'
            }).Count |
            Should -Be 1
    }

    It 'routes a retry only to the Member that remains pending after another Member completed' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $candidates = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -MemberTenantId $script:MemberId -Status 'AlreadyOnboarded' -ActiveRelationshipCount 2
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -MemberTenantId '00000000-0000-0000-0000-0000000000b3' -Status 'PendingOnboarding' -PendingInitialRequestCount 1
        )
        $script:RetriedMembers = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-GovernanceToolkitScript {
            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return $candidates
            }

            $script:RetriedMembers.Add([string] $Parameters.GovernedTenantFqdn)
            New-GovernanceOnboardingResult -MemberName 'Member 2' -MemberTenantFqdn ([string] $Parameters.GovernedTenantFqdn) -Status 'Onboarded'
        }
        Mock Read-GovernanceOnboardingActionSelection { 'All' }
        Mock Write-GovernanceOnboardingCandidateSummary {}

        $outcome = Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi)

        @($script:RetriedMembers) | Should -Be @('member2.example.com')
        @($outcome.Output | Where-Object Status -eq 'AlreadyOnboarded').Count | Should -Be 1
        @($outcome.Output | Where-Object Status -eq 'Onboarded').Count | Should -Be 1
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
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        @($selected | Where-Object { $null -ne $_ }).Count | Should -Be 0
        $lines | Should -Contain 'ONBOARDING-KANDIDAT AUSWÄHLEN'
        $lines | Should -Contain '[1] Member 1 | member1.example.com | Noch nicht onboardet'
        @($lines | Where-Object { $_ -like '*member2.example.com*' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Bitte eine sichtbare Member-Nummer oder*' }).Count | Should -Be 1
    }

    It 'localizes candidate labels without changing the selected structured status' {
        $candidate = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'PendingOnboarding'
        )
        $ui = New-FakeHostUi -Answers @('2')

        $captured = @(Read-GovernanceOnboardingMemberSelection -Candidate $candidate -HostUi $ui *>&1)
        $selected = @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[-1]
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'ONBOARDING-KANDIDAT AUSWÄHLEN'
        $lines | Should -Contain '[1] Member 1 | member1.example.com | Noch nicht onboardet'
        $lines | Should -Contain '[2] Member 2 | member2.example.com | Onboarding ausstehend'
        $selected.Status | Should -BeExactly 'PendingOnboarding'
    }

    It 'labels onboarding actions explicitly for one, all and pending-only work' {
        $candidate = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'PendingOnboarding'
        )
        $ui = New-FakeHostUi -Answers @('H')

        $captured = @(Read-GovernanceOnboardingActionSelection -Candidate $candidate -HostUi $ui *>&1)
        $choice = @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[-1]
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $choice | Should -BeExactly 'Back'
        $lines | Should -Contain 'ONBOARDING-AKTION AUSWÄHLEN'
        $lines | Should -Contain '[1] Einzelnen Onboarding-Kandidaten auswählen'
        $lines | Should -Contain 'Einen noch nicht onboardeten oder ausstehenden Member auswählen'
        $lines | Should -Contain '[2] Alle Onboarding-Kandidaten verarbeiten'
        $lines | Should -Contain 'Neue Onboardings starten und ausstehende Onboardings fortsetzen'
        $lines | Should -Contain '[3] Nur ausstehende Onboardings fortsetzen'
        $lines | Should -Contain 'Ausschließlich bereits begonnene Onboardings fortsetzen'
        $lines | Should -Contain '[H] Zurück zum Hauptmenü'
    }

    It 'omits the pending-only onboarding action when no PendingOnboarding candidate exists' {
        $candidate = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
        )
        $ui = New-FakeHostUi -Answers @('H')

        $captured = @(Read-GovernanceOnboardingActionSelection -Candidate $candidate -HostUi $ui *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        @($lines | Where-Object { $_ -like '[[]3] *' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Ausschließlich bereits begonnene Onboardings fortsetzen*' }).Count |
            Should -Be 0
    }

    It 'processes only PendingOnboarding candidates for the pending-only selection' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $script:PendingOnlyMembers = [System.Collections.Generic.List[string]]::new()
        $candidates = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
            New-GovernanceOnboardingCandidate -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'PendingOnboarding'
        )
        Mock Invoke-GovernanceToolkitScript {
            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return $candidates
            }

            $script:PendingOnlyMembers.Add([string] $Parameters.GovernedTenantFqdn)
            New-GovernanceOnboardingResult -MemberName 'Member 2' -MemberTenantFqdn ([string] $Parameters.GovernedTenantFqdn) -Status 'Onboarded'
        }
        Mock Read-GovernanceOnboardingActionSelection { 'Pending' }
        Mock Write-GovernanceOnboardingCandidateSummary {}

        $outcome = Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi)

        @($script:PendingOnlyMembers) | Should -Be @('member2.example.com')
        @($outcome.Output | Where-Object Status -eq 'Onboarded').Count | Should -Be 1
    }

    It 'returns a successful no-action outcome when pending-only selection has no PendingOnboarding candidate' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $candidates = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
        )
        Mock Invoke-GovernanceToolkitScript {
            if ($ScriptName -eq 'Find-GovernanceTenantOnboardingCandidate.ps1') {
                return $candidates
            }

            throw 'No onboarding script may run without a pending candidate.'
        }
        Mock Read-GovernanceOnboardingActionSelection { 'Pending' }
        Mock Write-GovernanceOnboardingCandidateSummary {}

        $captured = @(
            Invoke-GovernanceToolkitSelection -Selection '1' -MasterFqdn 'master.example.com' -ConfigPath $script:FakeStartupContext.ConfigurationPath -CommonOptions $script:CommonOpts -HostUi (New-FakeHostUi) *>&1
        )
        $outcome = @($captured | Where-Object { $_ -isnot [System.Management.Automation.InformationRecord] })[-1]
        $lines = @(Get-CapturedConsoleLines -Output $captured)

        $outcome.Completed | Should -BeTrue
        @($outcome.Output).Count | Should -Be 0
        @($lines | Where-Object { $_ -like '*Es gibt kein ausstehendes Onboarding.*' }).Count | Should -Be 1
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly -ParameterFilter {
            $ScriptName -eq 'Invoke-GovernanceTenantOnboarding.ps1'
        }
    }

    It 'shows descriptive onboarding status and result section titles' {
        $candidate = @(
            New-GovernanceOnboardingCandidate -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'NotOnboarded'
        )
        $result = @(
            New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'Onboarded'
        )

        $statusLines = @(
            Get-CapturedConsoleLines -Output (@(Write-GovernanceOnboardingCandidateSummary -Candidate $candidate *>&1)) |
                ForEach-Object { $_.Trim() }
        )
        $resultLines = @(
            Get-CapturedConsoleLines -Output (@(Write-GovernanceOnboardingResultSummary -Result $result *>&1)) |
                ForEach-Object { $_.Trim() }
        )

        $statusLines | Should -Contain 'ONBOARDING-STATUS'
        $statusLines | Should -Contain 'Übersicht der konfigurierten Member und ihres aktuellen Onboarding-Status'
        $resultLines | Should -Contain 'ONBOARDING-ERGEBNIS'
        $resultLines | Should -Contain 'Ergebnis der in diesem Lauf ausgewählten Onboarding-Vorgänge'
        $resultLines | Should -Not -Contain 'ONBOARDING-ZUSAMMENFASSUNG'
    }

    It 'renders numbered onboarding sections with compact no-change rows and independent numbering' {
        $results = @(
            New-GovernanceOnboardingResult -MemberName 'Already A' -MemberTenantFqdn 'already-a.example.com' -MemberTenantId $script:MemberId -Status 'AlreadyOnboarded' -RelationshipsVerified 2
            New-GovernanceOnboardingResult -MemberName 'Onboarded' -MemberTenantFqdn 'onboarded.example.com' -MemberTenantId $script:MemberId -Status 'Onboarded' -TemplatesRequired 2 -InitialRequestsCreated 2 -RequestsAccepted 2 -RelationshipsExpected 2 -RelationshipsVerified 2
            New-GovernanceOnboardingResult -MemberName 'Pending' -MemberTenantFqdn 'pending.example.com' -MemberTenantId $script:MemberId -Status 'PendingOnboarding' -InitialRequestsFound 1 -RelationshipsExpected 2 -RelationshipsVerified 1 -RequestsAccepted 0
            New-GovernanceOnboardingResult -MemberName 'Skipped' -MemberTenantFqdn 'skipped.example.com' -MemberTenantId $script:MemberId -Status 'Skipped'
            New-GovernanceOnboardingResult -MemberName 'Failed' -MemberTenantFqdn 'failed.example.com' -MemberTenantId $script:MemberId -Status 'Failed' -Error 'Sichere kompakte Fehlermeldung'
            New-GovernanceOnboardingResult -MemberName 'already-b.example.com' -MemberTenantFqdn 'already-b.example.com' -MemberTenantId $script:MemberId -Status 'AlreadyOnboarded' -RelationshipsVerified 1
        )

        $captured = @(Write-GovernanceOnboardingResultSummary -Result $results *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $joined = $lines -join [Environment]::NewLine

        $lines | Should -Contain 'BEREITS ONBOARDETE MEMBER'
        $lines | Should -Contain '[1] Already A | already-a.example.com | Aktive Beziehungen: 2'
        $lines | Should -Contain '[2] already-b.example.com | Aktive Beziehungen: 1'
        @($lines | Where-Object {
                $_ -match '^\[\d+\].*Bereits onboardet' -or
                $_ -match '^\[\d+\].*Keine Onboarding-Aktion erforderlich'
            }).Count |
            Should -Be 0
        @($lines | Where-Object { $_ -like '*Für diese Member ist keine Onboarding-Aktion erforderlich.*' }).Count |
            Should -Be 1
        @($lines | Where-Object { $_ -like '[[]*] *' -and $_ -like '*Aktive Beziehungen:*' }).Count |
            Should -Be 2

        $lines | Should -Contain 'NEU ONBOARDETE MEMBER'
        $lines | Should -Contain '[1] Onboarded | onboarded.example.com'
        $lines | Should -Contain 'Erwartete Beziehungen: 2 | Verifizierte Beziehungen: 2'
        $lines | Should -Contain 'Requests gefunden: 0 | Requests erstellt: 2 | Requests angenommen: 2'

        $lines | Should -Contain 'AUSSTEHENDE ONBOARDINGS'
        $lines | Should -Contain '[1] Pending | pending.example.com'
        $lines | Should -Contain 'Erwartete Beziehungen: 2 | Verifizierte Beziehungen: 1 | Weiterhin ausstehend: 1'
        $lines | Should -Contain 'Grund: Nicht angegeben'

        $lines | Should -Contain 'ÜBERSPRUNGENE MEMBER'
        $lines | Should -Contain '[1] Skipped | skipped.example.com'
        $lines | Should -Contain 'Keine Änderung durchgeführt.'

        $lines | Should -Contain 'FEHLGESCHLAGENE MEMBER'
        $lines | Should -Contain '[1] Failed | failed.example.com'
        $lines | Should -Contain 'Fehler: Sichere kompakte Fehlermeldung'
        @($lines | Where-Object { $_ -match '^\[1\]' }).Count | Should -Be 5
        $joined | Should -Not -Match 'onboarded\.example\.com \| Neu onboardet'
        @($results | ForEach-Object { $_.Status }) |
            Should -Be @('AlreadyOnboarded', 'Onboarded', 'PendingOnboarding', 'Skipped', 'Failed', 'AlreadyOnboarded')
    }

    It 'numbers compact AlreadyOnboarded rows continuously for at least four Members' {
        $results = @(
            foreach ($index in 1..4) {
                New-GovernanceOnboardingResult -MemberName "Member $index" -MemberTenantFqdn "member$index.example.com" -Status 'AlreadyOnboarded' -RelationshipsVerified $index
            }
        )

        $captured = @(Write-GovernanceOnboardingResultSummary -Result $results *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $compactRows = @(
            $lines | Where-Object {
                $_ -like '[[]*] *' -and $_ -like '*Aktive Beziehungen:*'
            }
        )

        $compactRows | Should -Be @(
            '[1] Member 1 | member1.example.com | Aktive Beziehungen: 1'
            '[2] Member 2 | member2.example.com | Aktive Beziehungen: 2'
            '[3] Member 3 | member3.example.com | Aktive Beziehungen: 3'
            '[4] Member 4 | member4.example.com | Aktive Beziehungen: 4'
        )
        @($lines | Where-Object { $_ -eq 'ONBOARDED' }).Count | Should -Be 0
        @($lines | Where-Object { $_ -like 'NEU ONBOARDETE MEMBER' }).Count | Should -Be 0
    }

    It 'preserves configured Member order within each onboarding status group' {
        $results = @(
            New-GovernanceOnboardingResult -MemberName 'Already Last' -MemberTenantFqdn 'member3.example.com' -Status 'AlreadyOnboarded' -RelationshipsVerified 3
            New-GovernanceOnboardingResult -MemberName 'Already First' -MemberTenantFqdn 'member1.example.com' -Status 'AlreadyOnboarded' -RelationshipsVerified 1
            New-GovernanceOnboardingResult -MemberName 'New Last' -MemberTenantFqdn 'member4.example.com' -Status 'Onboarded' -RelationshipsExpected 1 -RelationshipsVerified 1
            New-GovernanceOnboardingResult -MemberName 'New First' -MemberTenantFqdn 'member2.example.com' -Status 'Onboarded' -RelationshipsExpected 1 -RelationshipsVerified 1
        )
        $configuredOrder = @(
            'member1.example.com'
            'member2.example.com'
            'member3.example.com'
            'member4.example.com'
        )

        $captured = @(
            Write-GovernanceOnboardingResultSummary -Result $results -MemberOrder $configuredOrder *>&1
        )
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
        $alreadyRows = @($lines | Where-Object { $_ -like '[[]*] *Aktive Beziehungen:*' -or $_ -like '[[]*] * | * | Aktive Beziehungen:*' })

        $alreadyRows[0] | Should -BeExactly '[1] Already First | member1.example.com | Aktive Beziehungen: 1'
        $alreadyRows[1] | Should -BeExactly '[2] Already Last | member3.example.com | Aktive Beziehungen: 3'
        @($lines | Where-Object { $_ -eq '[1] New First | member2.example.com' }).Count | Should -Be 1
        @($lines | Where-Object { $_ -eq '[2] New Last | member4.example.com' }).Count | Should -Be 1
        ($lines.IndexOf('[1] Already First | member1.example.com | Aktive Beziehungen: 1')) |
            Should -BeLessThan ($lines.IndexOf('[2] Already Last | member3.example.com | Aktive Beziehungen: 3'))
    }

    It 'sorts grouped onboarding presentation by FQDN when configured order is unavailable' {
        $results = @(
            New-GovernanceOnboardingResult -MemberName 'zeta.example.com' -MemberTenantFqdn 'zeta.example.com' -Status 'AlreadyOnboarded' -RelationshipsVerified 1
            New-GovernanceOnboardingResult -MemberName 'alpha.example.com' -MemberTenantFqdn 'alpha.example.com' -Status 'AlreadyOnboarded' -RelationshipsVerified 2
        )

        $captured = @(Write-GovernanceOnboardingResultSummary -Result $results *>&1)
        $rows = @(
            (Get-CapturedConsoleLines -Output $captured) |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_ -like '[[]*] * | Aktive Beziehungen:*' }
        )

        $rows | Should -Be @(
            '[1] alpha.example.com | Aktive Beziehungen: 2'
            '[2] zeta.example.com | Aktive Beziehungen: 1'
        )
    }

    It 'omits empty onboarding status sections and performs no Graph call during rendering' {
        $result = @(
            New-GovernanceOnboardingResult -MemberName 'Only' -MemberTenantFqdn 'only.example.com' -Status 'AlreadyOnboarded' -RelationshipsVerified 1
        )
        Mock Invoke-Graph { throw 'Rendering must not call Graph.' }

        $captured = @(Write-GovernanceOnboardingResultSummary -Result $result *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'BEREITS ONBOARDETE MEMBER'
        $lines | Should -Not -Contain 'NEU ONBOARDETE MEMBER'
        $lines | Should -Not -Contain 'AUSSTEHENDE ONBOARDINGS'
        $lines | Should -Not -Contain 'ÜBERSPRUNGENE MEMBER'
        $lines | Should -Not -Contain 'FEHLGESCHLAGENE MEMBER'
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'keeps onboarding structured results and completion counts unchanged after grouped rendering' {
        $results = @(
            New-GovernanceOnboardingResult -MemberName 'Already' -MemberTenantFqdn 'already.example.com' -Status 'AlreadyOnboarded' -RelationshipsVerified 2
            New-GovernanceOnboardingResult -MemberName 'Pending' -MemberTenantFqdn 'pending.example.com' -Status 'PendingOnboarding' -Reason 'RolePropagationPending'
            New-GovernanceOnboardingResult -MemberName 'Failed' -MemberTenantFqdn 'failed.example.com' -Status 'Failed' -Error 'Failure'
        )
        $before = $results | ConvertTo-Json -Depth 10 -Compress
        $overview = Get-GovernanceOnboardingCompletionSummary -Result $results

        $null = @(Write-GovernanceOnboardingResultSummary -Result $results *>&1)

        ($results | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        @($results | ForEach-Object { $_.Status }) | Should -Be @('AlreadyOnboarded', 'PendingOnboarding', 'Failed')
        @($overview | ForEach-Object { $_.Label }) | Should -Be @(
            'Ausgewählte Member', 'Neu onboardet', 'Bereits onboardet',
            'Onboarding ausstehend', 'Übersprungen', 'Fehlgeschlagen'
        )
        @($overview | ForEach-Object { [int] $_.Count }) | Should -Be @(2, 0, 1, 1, 0, 1)
    }

    It 'routes visible option 4 only to the dedicated comparison handler and not to the legacy action dispatcher' {
        $script:ComparisonSelection = $null
        Mock Invoke-GovernanceComparisonMenuOperation {
            $script:ComparisonSelection = $Selection
            [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $true; Planned = $false; Output = @() }
        }
        Mock Invoke-GovernanceToolkitSelection { throw 'Visible option 4 must not use historical actions.' }
        Mock Show-GovernancePlannedOperation { throw 'Visible option 4 must not remain planned.' }

        $outcome = Invoke-GovernanceInteractiveMenuSelection `
            -Selection '4' `
            -MasterFqdn 'master.example.com' `
            -ConfigPath $script:FakeStartupContext.ConfigurationPath `
            -CommonOptions $script:CommonOpts

        $outcome.Handled | Should -BeTrue
        $outcome.Completed | Should -BeTrue
        $outcome.Planned | Should -BeFalse
        $script:ComparisonSelection | Should -BeExactly '4'
        Should -Invoke Invoke-GovernanceComparisonMenuOperation -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 0 -Exactly
        Should -Invoke Show-GovernancePlannedOperation -Times 0 -Exactly
    }

    It 'routes visible option 5 only to the dedicated update handler and not to legacy actions 5, 6 or 7' {
        $script:UpdateSelection = $null
        Mock Invoke-GovernanceUpdateMenuOperation {
            $script:UpdateSelection = $Selection
            [pscustomobject]@{
                Quit      = $false
                Handled   = $true
                Completed = $true
                Planned   = $false
                Output    = @()
            }
        }
        Mock Invoke-GovernanceToolkitSelection {
            throw 'Visible option 5 must not use a historical Action handler.'
        }
        Mock Show-GovernancePlannedOperation {
            throw 'Visible option 5 must not remain planned.'
        }

        $outcome = Invoke-GovernanceInteractiveMenuSelection `
            -Selection '5' `
            -MasterFqdn 'master.example.com' `
            -ConfigPath $script:FakeStartupContext.ConfigurationPath `
            -CommonOptions $script:CommonOpts

        $outcome.Completed | Should -BeTrue
        $outcome.Planned | Should -BeFalse
        $script:UpdateSelection | Should -BeExactly '5'
        Should -Invoke Invoke-GovernanceUpdateMenuOperation -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 0 -Exactly
        Should -Invoke Show-GovernancePlannedOperation -Times 0 -Exactly
    }

    It 'routes visible option 6 only to the cleanup handler and never to historical request creation (action 6)' {
        $script:CleanupSelection = $null
        Mock Invoke-GovernanceCleanupMenuOperation {
            $script:CleanupSelection = $Selection
            $script:CleanupTargetIds = @($TargetRelationshipId)
            [pscustomobject]@{ Quit = $false; Handled = $true; Completed = $true; Planned = $false; Output = @() }
        }
        Mock Invoke-GovernanceToolkitSelection { throw 'Visible option 6 must not use a historical Action handler.' }
        Mock Show-GovernancePlannedOperation { throw 'Visible option 6 must not remain planned.' }
        Mock Invoke-GovernanceToolkitScript { throw "Routing must not start a script directly ($ScriptName)." }

        $outcome = Invoke-GovernanceInteractiveMenuSelection `
            -Selection '6' `
            -MasterFqdn 'master.example.com' `
            -ConfigPath $script:FakeStartupContext.ConfigurationPath `
            -TargetRelationshipId @('c93dc7e9-3086-4468-8c25-64016d410377') `
            -CommonOptions $script:CommonOpts

        $outcome.Completed | Should -BeTrue
        $outcome.Planned | Should -BeFalse
        $script:CleanupSelection | Should -BeExactly '6'
        $script:CleanupTargetIds | Should -Be @('c93dc7e9-3086-4468-8c25-64016d410377')
        Should -Invoke Invoke-GovernanceCleanupMenuOperation -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitSelection -Times 0 -Exactly
        Should -Invoke Show-GovernancePlannedOperation -Times 0 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'reads relationships once and invokes the focused comparison script once for the all-configured scope' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $script:ComparisonCall = $null
        $members = @(
            [pscustomobject]@{
                MemberName = 'Member 1'
                MemberTenantFqdn = 'member1.example.com'
                TenantId = $script:MemberId
                Group = 'tenantGroupBank'
                Prefix = 'Bnk'
            }
            [pscustomobject]@{
                MemberName = 'Member 2'
                MemberTenantFqdn = 'member2.example.com'
                TenantId = '00000000-0000-0000-0000-0000000000b3'
                Group = 'tenantGroupInhouse'
                Prefix = 'Atr'
            }
        )
        $relationship = [pscustomobject]@{
            id               = 'rel-1'
            governedTenantId = $script:MemberId
            status           = 'active'
        }
        $script:ComparisonMembers = $members
        $script:ComparisonRelationships = @($relationship)
        $assessment = [pscustomobject]@{
            Member              = 'member1.example.com'
            AssessmentState     = 'Maintenance'
            MaintenanceEligible = $true
            Counts              = [pscustomobject]@{
                Actionable = 0
                Current = 1
                Missing = 0
                Stale = 0
                PendingRequest = 0
                Orphan = 0
                Empty = 0
                OtherGroup = 0
                DataUnavailable = 0
            }
        }
        $script:ComparisonAssessment = $assessment
        Mock Get-GovernanceConfiguredMemberMetadata { return $script:ComparisonMembers }
        Mock Get-MemberPreflightError {}
        Mock Read-GovernanceComparisonScope { 'AllMaintenanceMembers' }
        Mock Use-GovernanceSession { & $ScriptBlock }
        Mock Get-AllGovernanceRelationship { return $script:ComparisonRelationships }
        Mock Invoke-GovernanceToolkitScript {
            $script:ComparisonCall = $Parameters
            return $script:ComparisonAssessment
        }
        Mock Write-GovernanceMaintenanceAssessmentSummary {}
        Mock Get-GovernanceMaintenanceOverview {
            [pscustomobject]@{
                ProcessedMembers          = 1
                ActionableMembers         = 0
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers  = 0
                FailedMembers             = 0
            }
        }

        $parameters = @{
            Selection     = '4'
            MasterFqdn    = 'master.example.com'
            ConfigPath    = $script:FakeStartupContext.ConfigurationPath
            CommonOptions = $script:CommonOpts
        }
        $outcome = Invoke-GovernanceComparisonMenuOperation @parameters

        $outcome.Completed | Should -BeTrue
        @($outcome.Output).Count | Should -Be 1
        $script:ComparisonCall.AssessmentContract | Should -BeTrue
        @($script:ComparisonCall.PrefetchedMember).Count | Should -Be 2
        @($script:ComparisonCall.PrefetchedRelationship).Count | Should -Be 1
        Should -Invoke Get-AllGovernanceRelationship -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly
        Should -Invoke Write-GovernanceMaintenanceAssessmentSummary -Times 1 -Exactly
    }

    It 'restricts single-Member selection to Members with an active relationship' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $script:EligibleComparisonMembers = @()
        $script:ComparisonCall = $null
        $members = @(
            [pscustomobject]@{
                MemberName = 'Active Member'
                MemberTenantFqdn = 'member1.example.com'
                TenantId = $script:MemberId
                Group = 'tenantGroupBank'
                Prefix = 'Bnk'
            }
            [pscustomobject]@{
                MemberName = 'No Relationship'
                MemberTenantFqdn = 'member2.example.com'
                TenantId = '00000000-0000-0000-0000-0000000000b3'
                Group = 'tenantGroupInhouse'
                Prefix = 'Atr'
            }
        )
        $script:ComparisonMembers = $members
        $script:ComparisonRelationships = @(
            [pscustomobject]@{
                id               = 'rel-active'
                governedTenantId = $script:MemberId
                status           = 'active'
            }
        )
        $script:FakeStartupContext | Add-Member -MemberType NoteProperty `
            -Name 'ConfiguredMemberMetadata' -Value $script:ComparisonMembers
        $script:ComparisonContext = $script:FakeStartupContext
        Mock Get-GovernanceToolkitSessionContext { return $script:ComparisonContext }
        Mock Get-GovernanceConfiguredMemberMetadata {
            throw 'Cached startup Member metadata must be reused.'
        }
        Mock Get-MemberPreflightError {}
        Mock Read-GovernanceComparisonScope { 'OneMaintenanceMember' }
        Mock Use-GovernanceSession { & $ScriptBlock }
        Mock Get-AllGovernanceRelationship { return $script:ComparisonRelationships }
        Mock Read-GovernanceConfiguredMemberSelection {
            $script:EligibleComparisonMembers = @($ConfiguredMember)
            return $ConfiguredMember[0]
        }
        Mock Invoke-GovernanceToolkitScript {
            $script:ComparisonCall = $Parameters
            return [pscustomobject]@{
                Member            = 'member1.example.com'
                MemberName        = 'Active Member'
                MemberTenantFqdn  = 'member1.example.com'
                MemberTenantId    = $script:MemberId
                AssessmentState   = 'Maintenance'
                Counts            = $null
                Assessments       = @()
            }
        }
        Mock Write-GovernanceMaintenanceAssessmentSummary {}
        Mock Get-GovernanceMaintenanceOverview {
            [pscustomobject]@{
                ProcessedMembers          = 1
                ActionableMembers         = 0
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers  = 0
                FailedMembers             = 0
            }
        }

        $parameters = @{
            Selection     = '4'
            MasterFqdn    = 'master.example.com'
            ConfigPath    = $script:FakeStartupContext.ConfigurationPath
            CommonOptions = $script:CommonOpts
        }
        $outcome = Invoke-GovernanceComparisonMenuOperation @parameters

        Should -Invoke Get-MemberPreflightError -Times 2 -Exactly
        @($script:EligibleComparisonMembers | ForEach-Object { $_.MemberTenantFqdn }) |
            Should -Be @('member1.example.com')
        $script:ComparisonCall.GovernedTenantFqdn | Should -BeExactly 'member1.example.com'
        @($script:ComparisonCall.PrefetchedMember).Count | Should -Be 1
        $outcome.CompletionScope | Should -BeExactly 'Active Member'
        Should -Invoke Get-AllGovernanceRelationship -Times 1 -Exactly
    }

    It 'returns a no-completion outcome when single-Member comparison has no onboarded eligible Member' {
        $configuredMember = [pscustomobject]@{
            MemberName       = 'Not Onboarded'
            MemberTenantFqdn = 'member1.example.com'
            TenantId         = $script:MemberId
            Group            = 'tenantGroupBank'
            Prefix           = 'Bnk'
        }
        $script:FakeStartupContext | Add-Member -MemberType NoteProperty `
            -Name 'ConfiguredMemberMetadata' -Value @($configuredMember)
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        Mock Get-GovernanceConfiguredMemberMetadata {
            throw 'Cached startup Member metadata must be reused.'
        }
        Mock Get-MemberPreflightError {}
        Mock Read-GovernanceComparisonScope { 'OneMaintenanceMember' }
        Mock Use-GovernanceSession { & $ScriptBlock }
        Mock Get-AllGovernanceRelationship { @() }
        Mock Read-GovernanceConfiguredMemberSelection {
            throw 'No onboarding-ineligible Member may be offered.'
        }
        Mock Invoke-GovernanceToolkitScript {
            throw 'No comparison script may run without an eligible Member.'
        }

        $parameters = @{
            Selection     = '4'
            MasterFqdn    = 'master.example.com'
            ConfigPath    = $script:FakeStartupContext.ConfigurationPath
            CommonOptions = $script:CommonOpts
        }
        $outcome = Invoke-GovernanceComparisonMenuOperation @parameters

        $outcome.Handled | Should -BeTrue
        $outcome.Completed | Should -BeFalse
        @($outcome.Output).Count | Should -Be 0
        Should -Invoke Get-AllGovernanceRelationship -Times 1 -Exactly
        Should -Invoke Read-GovernanceConfiguredMemberSelection -Times 0 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
    }

    It 'runs visible option 5 with one relationship prefetch and the focused update script' {
        $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
        $script:UpdateCall = $null
        $script:UpdateRelationship = [pscustomobject]@{
            id               = 'rel-update'
            governedTenantId = $script:MemberId
            governingTenantId = $script:MasterId
            status           = 'active'
        }
        $configuredMember = [pscustomobject]@{
                MemberName       = 'Member 1'
                MemberTenantFqdn = 'member1.example.com'
                TenantId         = $script:MemberId
                Group            = 'tenantGroupBank'
                Prefix           = 'Bnk'
            }
        $script:FakeStartupContext | Add-Member `
            -MemberType NoteProperty `
            -Name 'ConfiguredMemberMetadata' `
            -Value @($configuredMember)
        Mock Read-GovernanceUpdateScope { 'AllMaintenanceMembers' }
        Mock Use-GovernanceSession { & $ScriptBlock }
        Mock Get-AllGovernanceRelationship { return $script:UpdateRelationship }
        Mock Invoke-GovernanceToolkitScript {
            $script:UpdateCall = [pscustomobject]@{
                ScriptName          = $ScriptName
                Parameters          = $Parameters
                SupportsStateChange = [bool] $SupportsStateChange
            }
            return [pscustomobject]@{
                MemberName       = 'Member 1'
                MemberTenantFqdn = 'member1.example.com'
                MemberTenantId   = $script:MemberId
                Status           = 'Updated'
                Items            = @()
            }
        }
        Mock Write-GovernanceMaintenanceUpdateSummary {}
        Mock Get-GovernanceMaintenanceUpdateOverview {
            [pscustomobject]@{
                ProcessedMembers        = 1
                UpdatedMembers          = 1
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers  = 0
                FailedMembers           = 0
                RequestsStillPending    = 0
            }
        }

        $parameters = @{
            Selection     = '5'
            MasterFqdn    = 'master.example.com'
            ConfigPath    = $script:FakeStartupContext.ConfigurationPath
            CommonOptions = $script:CommonOpts
        }
        $outcome = Invoke-GovernanceUpdateMenuOperation @parameters

        $outcome.Completed | Should -BeTrue
        $outcome.CompletionScope | Should -BeExactly 'Alle betroffenen Member'
        $outcome.UpdatedMembers | Should -Be 1
        $script:UpdateCall.ScriptName | Should -BeExactly 'Update-GovernanceRelationship.ps1'
        $script:UpdateCall.SupportsStateChange | Should -BeTrue
        @($script:UpdateCall.Parameters.PrefetchedRelationship).Count | Should -Be 1
        Should -Invoke Get-AllGovernanceRelationship -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly
        Should -Invoke Write-GovernanceMaintenanceUpdateSummary -Times 1 -Exactly
    }

    Context 'visible option [6] cleanup handler (Invoke-GovernanceCleanupMenuOperation)' {
        BeforeAll {
            # Option-[4]-Assessment zweier Member: Member 1 besitzt das Orphan c93dc7e9, Member 2 nur eine aktuelle Beziehung.
            function New-CleanupMenuAssessmentData {
                param([switch] $WithoutFinding)

                $secondMemberId = '00000000-0000-0000-0000-0000000000b3'
                $newRelationship = {
                    param([string] $Id, [string] $PolicyId, [object] $Version, [string] $GovernedTenantId)

                    [pscustomobject]@{
                        id                = $Id
                        governingTenantId = $script:MasterId
                        governedTenantId  = $GovernedTenantId
                        status            = 'active'
                        createdType       = 'approvedByAdmin'
                        creationDateTime  = '2026-01-15T10:00:00Z'
                        policySnapshot    = [pscustomobject]@{
                            policyId                               = $PolicyId
                            version                                = $Version
                            governedTenantCanTerminate             = $true
                            delegatedAdministrationRoleAssignments = @(
                                [pscustomobject]@{ roleTemplates = @([pscustomobject]@{ id = 'role-helpdesk'; name = 'Helpdesk Administrator' }) }
                            )
                            multiTenantApplicationsToProvision     = @()
                        }
                    }
                }
                $newAssessment = {
                    param([string] $Name, [string] $Fqdn, [string] $TenantId, [object] $Item)

                    [pscustomobject]@{
                        MemberName                 = $Name
                        MemberTenantFqdn           = $Fqdn
                        MemberTenantId             = $TenantId
                        AssessmentState            = 'Maintenance'
                        MaintenanceEligible        = $true
                        TemplateInventoryAvailable = $true
                        TemplateInventoryComplete  = $true
                        TemplateInventoryIds       = @('tpl-bnk-01', 'default')
                        Assessments                = @($Item)
                        RelationshipInventory      = @($Item.Relationships)
                        CompletedAt                = [DateTime]::UtcNow
                    }
                }
                $newItem = {
                    param([string] $State, [string] $TemplateId, [object] $Relationship)

                    [pscustomobject]@{
                        RelationshipState            = $State
                        TemplateId                   = $TemplateId
                        TemplateDisplayName          = 'Bnk-Tier1-01'
                        Relationships                = @($Relationship)
                        RequestState                 = 'None'
                        DuplicateActiveRelationships = $false
                        TemplateEmpty                = $false
                        Template                     = $null
                    }
                }
                $firstItem = if ($WithoutFinding) {
                    & $newItem 'Current' 'tpl-bnk-01' (& $newRelationship 'b1c2d3e4-0000-4000-8000-000000000001' 'tpl-bnk-01' 2 $script:MemberId)
                }
                else {
                    & $newItem 'Orphan' 'a1df24b0-bd55-4bd4-875b-4c160de5bf56' (& $newRelationship 'c93dc7e9-3086-4468-8c25-64016d410377' 'a1df24b0-bd55-4bd4-875b-4c160de5bf56' 1 $script:MemberId)
                }
                $secondItem = & $newItem 'Current' 'tpl-bnk-01' (& $newRelationship 'b1c2d3e4-0000-4000-8000-000000000002' 'tpl-bnk-01' 2 $secondMemberId)

                return [pscustomobject]@{
                    ConfiguredMember = @(
                        [pscustomobject]@{ MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; MemberTenantId = $script:MemberId; TenantId = $script:MemberId; ConfigurationResolved = $true; ConfigurationError = '' }
                        [pscustomobject]@{ MemberName = 'Member 2'; MemberTenantFqdn = 'member2.example.com'; MemberTenantId = $secondMemberId; TenantId = $secondMemberId; ConfigurationResolved = $true; ConfigurationError = '' }
                    )
                    Assessment       = @(
                        & $newAssessment 'Member 1' 'member1.example.com' $script:MemberId $firstItem
                        & $newAssessment 'Member 2' 'member2.example.com' $secondMemberId $secondItem
                    )
                    CapturedAt       = [DateTime]::UtcNow
                }
            }

            function New-CleanupMenuScriptResult {
                return [pscustomobject]@{
                    CleanupRunId     = '11111111-2222-4333-8444-555555555555'
                    MemberName       = 'Member 1'
                    MemberTenantFqdn = 'member1.example.com'
                    Status           = 'PartiallyTerminated'
                    CandidatesFound  = 2
                    Items            = @(
                        [pscustomobject]@{ Category = 'Candidate'; CandidateType = 'Orphan'; Outcome = 'TerminatedVerified'; ConfirmationDecision = 'Confirmed' }
                        [pscustomobject]@{ Category = 'Candidate'; CandidateType = 'Empty'; Outcome = 'SkippedByOperator'; ConfirmationDecision = 'Declined' }
                        [pscustomobject]@{ Category = 'Blocked'; CandidateType = ''; Outcome = ''; ConfirmationDecision = 'None' }
                    )
                }
            }
        }

        BeforeEach {
            $global:GovernanceToolkitSessionContext = $script:FakeStartupContext
            $script:CleanupCall = $null
            $script:OfferedCleanupRows = @()
            Mock Write-GovernanceRelationshipCleanupSummary {}
            Mock Invoke-GovernanceToolkitScript {
                $script:CleanupCall = [pscustomobject]@{
                    ScriptName          = $ScriptName
                    Parameters          = $Parameters
                    SupportsStateChange = [bool] $SupportsStateChange
                }

                return New-CleanupMenuScriptResult
            }
            $script:CleanupHandlerParameters = @{
                Selection     = '6'
                MasterFqdn    = 'master.example.com'
                ConfigPath    = $script:FakeStartupContext.ConfigurationPath
                CommonOptions = $script:CommonOpts
            }
        }

        It 'runs scope [1] through the focused cleanup script once, without its own assessment or a Member list' {
            Mock Read-GovernanceCleanupScope { 'AllCleanupMembers' }
            Mock Get-GovernanceRelationshipCleanupAssessment { throw 'Scope [1] leaves the single assessment to the focused script.' }
            Mock Read-GovernanceCleanupMemberSelection { throw 'Scope [1] offers no Member selection.' }
            $parameters = $script:CleanupHandlerParameters
            $parameters.TargetRelationshipId = @(' c93dc7e9-3086-4468-8c25-64016d410377 ', '')

            $outcome = Invoke-GovernanceCleanupMenuOperation @parameters

            $outcome.Handled | Should -BeTrue
            $outcome.Completed | Should -BeTrue
            $outcome.CompletionScope | Should -BeExactly 'Alle betroffenen Member'
            $outcome.ProcessedMembers | Should -Be 1
            $outcome.CleanedMembers | Should -Be 0
            $outcome.PartiallyCleanedMembers | Should -Be 1
            $outcome.TerminatedRelationships | Should -Be 1
            $outcome.DeclinedCandidates | Should -Be 1
            $outcome.BlockedItems | Should -Be 1
            $outcome.FailedCandidates | Should -Be 0
            $script:CleanupCall.ScriptName | Should -BeExactly 'Remove-GovernanceRelationshipCandidate.ps1'
            $script:CleanupCall.SupportsStateChange | Should -BeTrue
            $script:CleanupCall.Parameters.GoverningTenantFqdn | Should -BeExactly 'master.example.com'
            $script:CleanupCall.Parameters.ConfigurationPath | Should -BeExactly $script:FakeStartupContext.ConfigurationPath
            $script:CleanupCall.Parameters.RelationshipId | Should -Be @('c93dc7e9-3086-4468-8c25-64016d410377')
            $script:CleanupCall.Parameters.TimeoutMinutes | Should -Be 15
            $script:CleanupCall.Parameters.ContainsKey('GovernedTenantFqdn') | Should -BeFalse
            $script:CleanupCall.Parameters.ContainsKey('PrefetchedAssessment') | Should -BeFalse
            $script:CleanupCall.Parameters.ContainsKey('LegacyCandidateTermination') | Should -BeFalse
            Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly
            Should -Invoke Write-GovernanceRelationshipCleanupSummary -Times 1 -Exactly
        }

        It 'assesses once for scope [2], offers only Members with findings and passes the assessment as prefetch' {
            $script:CleanupAssessmentData = New-CleanupMenuAssessmentData
            Mock Read-GovernanceCleanupScope { 'OneCleanupMember' }
            Mock Use-GovernanceSession { & $ScriptBlock }
            Mock Get-GovernanceRelationshipCleanupAssessment { $script:CleanupAssessmentData }
            Mock Read-GovernanceCleanupMemberSelection {
                $script:OfferedCleanupRows = @($MemberRow)

                return $MemberRow[0]
            }
            $parameters = $script:CleanupHandlerParameters

            $outcome = Invoke-GovernanceCleanupMenuOperation @parameters

            $outcome.Completed | Should -BeTrue
            $outcome.CompletionScope | Should -BeExactly 'Member 1'
            $script:OfferedCleanupRows.Count | Should -Be 1
            $script:OfferedCleanupRows[0].MemberTenantFqdn | Should -BeExactly 'member1.example.com'
            $script:OfferedCleanupRows[0].Orphan | Should -Be 1
            $script:OfferedCleanupRows[0].Empty | Should -Be 0
            $script:CleanupCall.Parameters.GovernedTenantFqdn | Should -BeExactly 'member1.example.com'
            @($script:CleanupCall.Parameters.PrefetchedAssessment).Count | Should -Be 2
            $script:CleanupCall.Parameters.ContainsKey('RelationshipId') | Should -BeFalse
            Should -Invoke Get-GovernanceRelationshipCleanupAssessment -Times 1 -Exactly
            Should -Invoke Read-GovernanceCleanupMemberSelection -Times 1 -Exactly
            Should -Invoke Invoke-GovernanceToolkitScript -Times 1 -Exactly
        }

        It 'returns to the main menu on H without assessment, selection or script' {
            Mock Read-GovernanceCleanupScope { $null }
            Mock Get-GovernanceRelationshipCleanupAssessment { throw 'H must not assess.' }
            $parameters = $script:CleanupHandlerParameters

            $outcome = Invoke-GovernanceCleanupMenuOperation @parameters

            $outcome.Handled | Should -BeTrue
            $outcome.Completed | Should -BeFalse
            @($outcome.Output).Count | Should -Be 0
            Should -Invoke Get-GovernanceRelationshipCleanupAssessment -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        }

        It 'ends scope [2] without a Member list when no configured Member has a cleanup finding' {
            $script:CleanupAssessmentData = New-CleanupMenuAssessmentData -WithoutFinding
            $script:CleanupHandlerMessages = [System.Collections.Generic.List[string]]::new()
            Mock Write-Log { $script:CleanupHandlerMessages.Add([string] $Message) }
            Mock Read-GovernanceCleanupScope { 'OneCleanupMember' }
            Mock Use-GovernanceSession { & $ScriptBlock }
            Mock Get-GovernanceRelationshipCleanupAssessment { $script:CleanupAssessmentData }
            Mock Read-GovernanceCleanupMemberSelection { throw 'No Member without findings may be offered.' }
            $parameters = $script:CleanupHandlerParameters

            $outcome = Invoke-GovernanceCleanupMenuOperation @parameters

            $outcome.Completed | Should -BeFalse
            $script:CleanupHandlerMessages | Should -Contain 'Es wurden keine sicher beendbaren verwaisten oder leeren Beziehungen gefunden.'
            Should -Invoke Read-GovernanceCleanupMemberSelection -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        }

        It 'rejects any selection other than 6' {
            $parameters = $script:CleanupHandlerParameters
            $parameters.Selection = '9'

            { Invoke-GovernanceCleanupMenuOperation @parameters } | Should -Throw -ExpectedMessage '*nur sichtbare Menüoption `[6`]*'
        }
    }

    It 'renders normalized comparison sections without re-emitting raw Graph objects' {
        $result = [pscustomobject]@{
            MemberName          = 'Member 1'
            MemberTenantFqdn    = 'member1.example.com'
            AssessmentState     = 'Maintenance'
            AssessmentReason    = 'Aktiv'
            Counts              = [pscustomobject]@{
                Current = 1
                Missing = 1
                Stale = 0
                PendingRequest = 1
                Orphan = 0
                Empty = 0
                OtherGroup = 0
                DataUnavailable = 1
                DuplicateRelationships = 0
                DuplicateRequests = 0
                Actionable = 3
            }
            Assessments         = @(
                [pscustomobject]@{
                    TemplateDisplayName = 'Bnk-Tier0-01'
                    RelationshipState   = 'Missing'
                    RequestState        = 'Pending'
                    ClassificationReason = 'Beziehung fehlt.'
                    PendingRequestIds   = @('request-1')
                    ActionRequired      = $true
                }
                [pscustomobject]@{
                    TemplateDisplayName = 'Bnk-Tier1-01'
                    RelationshipState   = 'DataUnavailable'
                    RequestState        = 'None'
                    ClassificationReason = 'Zuweisungen fehlen.'
                    PendingRequestIds   = @()
                    ActionRequired      = $true
                }
            )
            Diagnostics         = @('Diagnose ohne Graph-Rohobjekt')
            OriginalObject      = [pscustomobject]@{ secret = 'must-not-render' }
        }
        Mock Invoke-Graph { throw 'Rendering must stay local.' }

        $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result @($result) *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join "`n"

        $joined | Should -Match 'BEZIEHUNGSPFLEGE'
        $joined | Should -Match 'Member 1 \| member1\.example\.com'
        $joined | Should -Match 'Bnk-Tier0-01'
        $joined | Should -Match 'Optional bereitstellen:'
        $joined | Should -Match 'Daten nicht verfügbar'
        $joined | Should -Not -Match 'member1\.example\.com \| member1\.example\.com'
        $joined | Should -Not -Match 'must-not-render'
        Should -Invoke Invoke-Graph -Times 0 -Exactly
    }

    It 'renders a missing friendly Member name as exactly one FQDN and never invents a name' {
        $result = [pscustomobject]@{
            Member              = 'm365x61557987.onmicrosoft.com'
            MemberName          = $null
            MemberTenantFqdn    = 'm365x61557987.onmicrosoft.com'
            MemberTenantId      = $script:MemberId
            AssessmentState     = 'Maintenance'
            AssessmentReason    = 'Aktiv'
            Counts              = [pscustomobject]@{
                Current = 1
                Missing = 0
                Stale = 0
                PendingRequest = 0
                Orphan = 0
                Empty = 0
                OtherGroup = 0
                DuplicateRelationships = 0
                DuplicateRequests = 0
                UnknownRequest = 0
                DataUnavailable = 0
            }
            Assessments = @()
            Diagnostics = @()
        }

        $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result @($result) *>&1)
        $lines = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })

        $lines | Should -Contain 'm365x61557987.onmicrosoft.com'
        @($lines | Where-Object {
                $_ -match 'm365x61557987\.onmicrosoft\.com \| m365x61557987\.onmicrosoft\.com'
            }).Count | Should -Be 0
    }

    It 'formats comparison Member identity as name and FQDN, with tenant ID only as last resort' {
        Format-GovernanceMemberIdentity -Identity ([pscustomobject]@{
                MemberName       = 'Member002'
                MemberTenantFqdn = 'm365x61557987.onmicrosoft.com'
                MemberTenantId   = 'id-2'
            }) | Should -BeExactly 'Member002 | m365x61557987.onmicrosoft.com'
        Format-GovernanceMemberIdentity -Identity ([pscustomobject]@{
                MemberName       = 'Member001'
                MemberTenantFqdn = 'm365b494960.onmicrosoft.com'
                MemberTenantId   = 'id-1'
            }) | Should -BeExactly 'Member001 | m365b494960.onmicrosoft.com'
        Format-GovernanceMemberIdentity -Identity ([pscustomobject]@{
                MemberName       = 'm365x61557987.onmicrosoft.com'
                MemberTenantFqdn = 'm365x61557987.onmicrosoft.com'
                MemberTenantId   = 'id-duplicate'
            }) | Should -BeExactly 'm365x61557987.onmicrosoft.com'
        Format-GovernanceMemberIdentity -Identity ([pscustomobject]@{
                MemberName       = $null
                MemberTenantFqdn = ''
                MemberTenantId   = 'id-unknown'
            }) | Should -BeExactly 'id-unknown'
    }

    It 'renders onboarding-required, pending-onboarding and failed Members in separate comparison sections' {
        $results = @(
            [pscustomobject]@{
                MemberName = 'Initial Member'
                MemberTenantFqdn = 'initial.example.com'
                MemberTenantId = 'initial-id'
                AssessmentState = 'InitialOnboardingRequired'
                Counts = $null
                Assessments = @()
            }
            [pscustomobject]@{
                MemberName = 'Pending Member'
                MemberTenantFqdn = 'pending.example.com'
                MemberTenantId = 'pending-id'
                AssessmentState = 'PendingOnboarding'
                Counts = [pscustomobject]@{
                    Current = 0
                    Missing = 0
                    Stale = 0
                    PendingRequest = 1
                    Orphan = 0
                    Empty = 0
                    OtherGroup = 0
                    DuplicateRelationships = 0
                    DuplicateRequests = 0
                    UnknownRequest = 0
                    DataUnavailable = 0
                }
                Assessments = @()
            }
            [pscustomobject]@{
                MemberName = 'Failed Member'
                MemberTenantFqdn = 'failed.example.com'
                MemberTenantId = 'failed-id'
                AssessmentState = 'Failed'
                Error = 'Sichere Fehlerbeschreibung'
                Counts = $null
                Assessments = @()
            }
        )

        $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
        $joined = (Get-CapturedConsoleLines -Output $captured) -join "`n"

        $joined | Should -Match 'ONBOARDING ERFORDERLICH'
        $joined | Should -Match 'Initial Member \| initial\.example\.com'
        $joined | Should -Match 'AUSSTEHENDES ONBOARDING'
        $joined | Should -Match 'Pending Member \| pending\.example\.com'
        $joined | Should -Match 'FEHLGESCHLAGENE MEMBER'
        $joined | Should -Match 'Failed Member \| failed\.example\.com'
        $joined | Should -Match 'Fehler: Sichere Fehlerbeschreibung'
        $joined | Should -Not -Match 'initial\.example\.com \| initial\.example\.com'
        $joined | Should -Not -Match 'pending\.example\.com \| pending\.example\.com'
        $joined | Should -Not -Match 'failed\.example\.com \| failed\.example\.com'
        $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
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
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @sessionParams *>&1

        $script:StartupSequence | Should -Be @('authenticate-master', 'write-header', 'show-menu')
        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        $global:GovernanceToolkitSessionContext | Should -Be $script:StartupContext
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
            [System.InvalidOperationException]::new(
                'Graph failed (request-id: request-123, client-request-id: client-789, correlation-id: correlation-456)'
            ),
            'GraphFailed',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null
        )

        $correlation = Get-GovernanceDiagnosticCorrelation -ErrorRecord $record

        $correlation.RequestId | Should -BeExactly 'request-123'
        $correlation.ClientRequestId | Should -BeExactly 'client-789'
        $correlation.CorrelationId | Should -BeExactly 'correlation-456'

        $clientOnlyRecord = [System.Management.Automation.ErrorRecord]::new(
            [System.InvalidOperationException]::new('Graph failed (client-request-id: client-only-789)'),
            'GraphFailed',
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null
        )
        $clientOnly = Get-GovernanceDiagnosticCorrelation -ErrorRecord $clientOnlyRecord

        $clientOnly.ClientRequestId | Should -BeExactly 'client-only-789'
        $clientOnly.CorrelationId | Should -BeExactly 'client-only-789'
        $clientOnly.RequestId | Should -BeNullOrEmpty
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

        $ui = New-FakeHostUi -Answers @('2', 'R', 'H', 'Q')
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

    It 'routes an AssessmentState Failed comparison result through retry diagnostics' {
        $script:ComparisonMenuAttempts = 0
        Mock Initialize-GovernanceToolkitContext { $script:StartupContext }
        Mock Write-GovernanceToolkitHeader {}
        Mock Stop-GovernanceToolkitContext {}
        Mock Show-GovernanceToolkitMenu {}
        Mock Invoke-GovernanceComparisonMenuOperation {
            $script:ComparisonMenuAttempts += 1

            if ($script:ComparisonMenuAttempts -eq 1) {
                $errorRecord = [System.Management.Automation.ErrorRecord]::new(
                    [System.InvalidOperationException]::new('Comparison request inventory failed'),
                    'ComparisonRequestReadFailed',
                    [System.Management.Automation.ErrorCategory]::InvalidOperation,
                    'master.example.com'
                )
                Register-GovernanceOperationError -ErrorRecord $errorRecord -Tenant 'master.example.com'
                return [pscustomobject]@{
                    Quit      = $false
                    Handled   = $true
                    Completed = $true
                    Output    = @(
                        [pscustomobject]@{
                            Member          = 'member1.example.com'
                            MemberTenantFqdn = 'member1.example.com'
                            AssessmentState = 'Failed'
                            Error           = 'Comparison request inventory failed'
                        }
                    )
                }
            }

            [pscustomobject]@{
                Quit                       = $false
                Handled                    = $true
                Completed                  = $true
                Output                     = @()
                CompletionScope            = 'Alle konfigurierten Member'
                ProcessedMembers           = 1
                ActionableMembers          = 0
                OnboardingRequiredMembers  = 0
                PendingOnboardingMembers   = 0
                FailedMembers              = 0
            }
        }

        $ui = New-FakeHostUi -Answers @('4', 'R', 'H', 'Q')
        $parameters = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $null = Start-GovernanceToolkitSession @parameters *>&1

        $script:ComparisonMenuAttempts | Should -Be 2
        Should -Invoke Initialize-GovernanceToolkitContext -Times 1 -Exactly
        Should -Invoke Invoke-GovernanceComparisonMenuOperation -Times 2 -Exactly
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

        $ui = New-FakeHostUi -Answers @('2', 'H', 'Q')
        $params = @{
            MasterFqdn                  = 'master.example.com'
            ConfigPath                  = 'C:\Config\governanceRelationships.json'
            RoleActivationDurationHours = 2
            DurationWasSupplied         = $true
            CommonOptions               = $script:StartupCommonOptions
            HostUi                      = $ui
        }
        $capturedOutput = @(Start-GovernanceToolkitSession @params *>&1)

        Should -Invoke Invoke-GovernanceToolkitSelection -Times 2 -Exactly
        Should -Invoke Show-GovernanceToolkitMenu -Times 2 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
        $capturedLines = @(Get-CapturedConsoleLines -Output $capturedOutput)
        $capturedLines | Should -Contain 'HAUPTMENÜ'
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

        $lines | Should -Contain 'TOOLKIT FÜR GOVERNANCE-BEZIEHUNGEN'
        @($lines | Where-Object { $_ -match '^Master: master\.example\.com \| Member: \d+$' }).Count | Should -Be 1
        $joined | Should -Match 'Konto: admin@master\.example\.com \| Rolle: '
        $joined | Should -Match 'Tenant Governance Administrator \(aktiviert \d{2}:\d{2}–\d{2}:\d{2} Uhr\)'
        $joined | Should -Match 'Global Administrator \(dauerhaft aktiv\)'
        @($lines | Where-Object { $_ -like '*aktiviert *–* Uhr*' }).Count | Should -Be 1
        # Die PowerShell-Version erscheint nur mit -Diagnostic.
        $joined | Should -Not -Match 'PowerShell 7\.6\.10'
        $joined | Should -Not -Match '(?i)PIM-Rolle:\s*\d{2}:\d{2}'
        $lines.Count | Should -BeLessOrEqual 6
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
            ExtraTemplates         = @()
            TerminatedRelationshipIds = [System.Collections.Generic.List[string]]::new()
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
            $state.GraphCalls.Add([pscustomobject]@{ TenantId = $TenantId; Method = $Method; Url = $Url; Body = $Body; Headers = $Headers })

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
                        description                            = 'Bank-Policy'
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
                $templates = @($templates) + @($state.ExtraTemplates | Where-Object { $null -ne $_ })
                $templateIdMatch = [regex]::Match([string] $Url, '/governancePolicyTemplates/(?<id>[^/?]+)$')

                # Exakte Template-Lesezugriffe der sichtbaren Option [6]: gefundenes Template oder HTTP 404.
                if ($templateIdMatch.Success) {
                    $requestedTemplate = @($templates | Where-Object { [string] $_.id -eq $templateIdMatch.Groups['id'].Value })

                    if ($requestedTemplate.Count -eq 1) {
                        return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = $requestedTemplate[0]; Headers = @{} })
                    }

                    return @([pscustomobject]@{
                            Success    = $false
                            StatusCode = 404
                            Body       = [pscustomobject]@{ error = [pscustomobject]@{ code = 'Request_ResourceNotFound'; message = 'Die Ressource wurde nicht gefunden.' } }
                            Error      = 'Not Found'
                            Headers    = @{}
                        })
                }

                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = $templates } })
            }
            $relationshipIdMatch = [regex]::Match([string] $Url, '/governanceRelationships/(?<id>[^/?]+)$')

            # Exakte Beziehungs-Lesezugriffe der sichtbaren Option [6] gegen CustomRelationships; beendete IDs melden terminated.
            if ($Method -eq 'GET' -and $relationshipIdMatch.Success) {
                $requestedRelationshipId = $relationshipIdMatch.Groups['id'].Value
                $requestedRelationship = @(
                    @($state.CustomRelationships) | Where-Object { $null -ne $_ -and [string] $_.id -eq $requestedRelationshipId }
                )

                if ($requestedRelationship.Count -eq 1) {
                    $relationshipCopy = $requestedRelationship[0] | ConvertTo-Json -Depth 12 | ConvertFrom-Json

                    if ($state.TerminatedRelationshipIds.Contains($requestedRelationshipId)) {
                        $relationshipCopy.status = 'terminated'
                    }

                    return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = $relationshipCopy; Headers = @{} })
                }

                return @([pscustomobject]@{
                        Success    = $false
                        StatusCode = 404
                        Body       = [pscustomobject]@{ error = [pscustomobject]@{ code = 'Request_ResourceNotFound'; message = 'Die Ressource wurde nicht gefunden.' } }
                        Error      = 'Not Found'
                        Headers    = @{}
                    })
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
                $state.TerminatedRelationshipIds.Add(([string] $Url).Split('/')[-1])
                $patchHeaders = @{ 'request-id' = 'toolkit-patch-request-01' }

                if ($null -ne $Headers -and $Headers.ContainsKey('client-request-id')) {
                    $patchHeaders['client-request-id'] = [string] $Headers['client-request-id']
                }

                return @([pscustomobject]@{ Success = $true; StatusCode = 204; Body = $null; Headers = $patchHeaders })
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
        $templateJwt = New-ToolkitTestJwt -Claims @{
            tid  = $global:ToolkitTest.MasterId
            upn  = 'admin@master.example.com'
            scp  = ($script:TemplateMasterRequiredScopes -join ' ')
            wids = @($global:ToolkitTest.TgaRoleId)
            iat  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            exp  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
        }
        $global:ToolkitTest.FakeEngine.Msal.Tokens[$global:ToolkitTest.MasterId] = $templateJwt
        Mock Show-GovernanceOperationCompletion {}
        $output = & $scriptPath -GoverningTenantFqdn 'master.example.com' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $templates = @($output)

        $templates.Count | Should -Be 1
        $templates[0].Id | Should -BeExactly 'tpl-bnk-01'
        $templates[0].DisplayName | Should -BeExactly 'Bnk-Tier1-01'
        $templates[0].Description | Should -BeExactly 'Bank-Policy'
        $templates[0].Version | Should -Be 2
        $templates[0].RoleCount | Should -Be 1
        $templates[0].RoleAssignmentsAvailable | Should -BeTrue
        $templates[0].OriginalObject.displayName | Should -BeExactly 'Bnk-Tier1-01'
        @($templates[0].delegatedAdministrationRoleAssignments).Count | Should -Be 1
        @($templates[0].delegatedAdministrationRoleAssignments[0].roleTemplates).Count | Should -Be 2
        $templates[0].delegatedAdministrationRoleAssignments[0].roleTemplates.name |
            Should -Be @('Tenant Governance Administrator', 'Tenant Governance Relationship Administrator')
        @($templates[0].multiTenantApplicationsToProvision).Count | Should -Be 0
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/settings*' }) |
            Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governancePolicyTemplates*' }).Count |
            Should -Be 1
        Should -Invoke Stop-AzureApiEngine -Times 1 -Exactly
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'rejects conflicting or multiple direct template filters before authentication' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceTemplate.ps1'

        {
            & $scriptPath -GoverningTenantFqdn 'master.example.com' -Prefix 'Bnk' `
                -GovernedTenantFqdn 'member.example.com' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        } | Should -Throw -ExpectedMessage '*Prefix*GovernedTenantFqdn*gemeinsam*'

        {
            & $scriptPath -GoverningTenantFqdn 'master.example.com' `
                -GovernedTenantFqdn @('member1.example.com', 'member2.example.com') `
                -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        } | Should -Throw -ExpectedMessage '*höchstens einen Member*'

        {
            & $scriptPath -GoverningTenantFqdn 'master.example.com' `
                -GovernedTenantFqdn 'member.example.com' `
                -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        } | Should -Throw -ExpectedMessage '*ConfigurationPath*erforderlich*'

        @($global:ToolkitTest.ConnectedTenants).Count | Should -Be 0
        @($global:ToolkitTest.GraphCalls).Count | Should -Be 0
    }

    It 'uses ConfigurationPath only to resolve one Member group without authenticating that Member' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceTemplate.ps1'
        $output = @(
            & $scriptPath -GoverningTenantFqdn 'master.example.com' `
                -GovernedTenantFqdn 'member.example.com' `
                -ConfigurationPath $global:ToolkitTest.ConfigFile `
                -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $output.DisplayName | Should -Be @('Bnk-Tier1-01')
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governancePolicyTemplates*' }).Count |
            Should -Be 1
    }

    It 'runs Get-GovernanceRelationship.ps1 read-only for all relationships [3] and for a specified Member [4]' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        $relationshipJwt = New-ToolkitTestJwt -Claims @{
            tid  = $global:ToolkitTest.MasterId
            upn  = 'admin@master.example.com'
            scp  = ($script:RelationshipReadMasterRequiredScopes -join ' ')
            wids = @($global:ToolkitTest.TgaRoleId)
            iat  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            exp  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
        }
        $global:ToolkitTest.FakeEngine.Msal.Tokens[$global:ToolkitTest.MasterId] = $relationshipJwt
        Mock Show-GovernanceOperationCompletion {}

        $all = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)
        $filtered = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)

        $all.Count | Should -Be 2
        $filtered.Count | Should -Be 2
        @($all | ForEach-Object { $_.status }) | Should -Be @('active', 'active')
        @($filtered | Where-Object { $_.governedTenantId -ne $global:ToolkitTest.MemberId }).Count | Should -Be 0
        @($global:ToolkitTest.ConnectedTenants | Select-Object -Unique) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/settings*' }) |
            Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceRequests*' }) |
            Should -BeNullOrEmpty
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'preserves legacy raw all-Master output before the visible configured-Member filter is opted in' {
        $unconfiguredId = '00000000-0000-0000-0000-0000000000f4'
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-configured'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                governedTenantName = 'Member002'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
            [pscustomobject]@{
                id                 = 'rel-unconfigured'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $unconfiguredId
                governedTenantName = 'Other Tenant'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-other'; version = '1' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'

        $output = @(
            & $scriptPath -GoverningTenantFqdn 'master.example.com' -RelationshipStatus 'All' `
                -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $output.id | Should -Be @('rel-configured', 'rel-unconfigured')
        @($output | Where-Object { $null -ne $_.PSObject.Properties['OriginalObject'] }).Count | Should -Be 0
    }

    It 'returns the normalized inventory of configured and unconfigured tenants by default and preserves OriginalObject and future status data' {
        $unconfiguredId = '00000000-0000-0000-0000-0000000000f4'
        $configuredRelationship = [pscustomobject]@{
            id                 = 'rel-configured'
            governingTenantId  = $global:ToolkitTest.MasterId
            governedTenantId   = $global:ToolkitTest.MemberId
            governedTenantName = 'Member002'
            status             = 'futureStatus'
            createdType        = 'approvedByAdmin'
            createdDateTime    = '2026-11-27T11:24:00Z'
            futureGraphField   = 'preserved'
            policySnapshot     = [pscustomobject]@{
                policyId = 'tpl-bnk-01'
                version  = '2'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ roleTemplates = @([pscustomobject]@{ id = 'role-1'; name = 'Role 1' }) }
                )
                multiTenantApplicationsToProvision = @(
                    [pscustomobject]@{ appId = 'app-1'; displayName = 'Application 1' }
                )
            }
        }
        $unconfiguredRelationship = [pscustomobject]@{
            id                 = 'rel-unconfigured'
            governingTenantId  = $global:ToolkitTest.MasterId
            governedTenantId   = $unconfiguredId
            governedTenantName = 'Other Tenant'
            status             = 'active'
            policySnapshot     = [pscustomobject]@{ policyId = 'tpl-other'; version = '1' }
        }
        $global:ToolkitTest.CustomRelationships = @($unconfiguredRelationship, $configuredRelationship)
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            InventoryContract   = $true
            RelationshipStatus  = 'All'
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        $output = @(& $scriptPath @parameters 6>$null)

        $output.Count | Should -Be 2
        $output[0].RelationshipId | Should -BeExactly 'rel-configured'
        $output[0].Status | Should -BeExactly 'futureStatus'
        $output[0].GovernedTenantId | Should -BeExactly $global:ToolkitTest.MemberId
        $output[0].MemberName | Should -BeExactly 'Member002'
        $output[0].MemberTenantFqdn | Should -BeExactly 'member.example.com'
        $output[0].MemberConfigurationState | Should -BeExactly 'Konfiguriert'
        $output[0].PolicyTemplateId | Should -BeExactly 'tpl-bnk-01'
        $output[0].PolicyTemplateDisplayName | Should -BeExactly 'Bnk-Tier1-01'
        $output[0].PolicyTemplateVersion | Should -Be 2
        $output[0].RelationshipType | Should -BeExactly 'approvedByAdmin'
        $output[0].TemplateManagementState | Should -BeExactly 'ManagedTemplate'
        $output[0].TemplateExists | Should -BeTrue
        $output[0].IsSystemRelationship | Should -BeFalse
        @($output[0].DelegatedRoleSnapshot).Count | Should -Be 1
        @($output[0].ApplicationSnapshot).Count | Should -Be 1
        [object]::ReferenceEquals($output[0].OriginalObject, $configuredRelationship) | Should -BeTrue
        $output[0].OriginalObject.futureGraphField | Should -BeExactly 'preserved'
        $output[1].RelationshipId | Should -BeExactly 'rel-unconfigured'
        $output[1].MemberConfigurationState | Should -BeExactly 'Nicht konfiguriert'
        $output[1].GovernedTenantName | Should -BeExactly 'Other Tenant'
        [object]::ReferenceEquals($output[1].OriginalObject, $unconfiguredRelationship) | Should -BeTrue
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceRequests*' }) |
            Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceInvitations*' }) |
            Should -BeNullOrEmpty
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governanceRelationships*' }).Count |
            Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/governancePolicyTemplates*' }).Count |
            Should -Be 1
    }

    It 'keeps <Switch> as the configured-only view of the inventory' -ForEach @(
        @{ Switch = '-ConfiguredMembersOnly'; Extra = @{ ConfiguredMembersOnly = $true } }
        @{ Switch = '-RelationshipScope ConfiguredMembers'; Extra = @{ RelationshipScope = 'ConfiguredMembers' } }
    ) {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-configured'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                governedTenantName = 'Member002'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            }
            [pscustomobject]@{
                id                 = 'rel-unconfigured'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = '00000000-0000-0000-0000-0000000000f4'
                governedTenantName = 'Other Tenant'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-other'; version = '1' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            InventoryContract   = $true
            RelationshipStatus  = 'Active'
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        foreach ($key in $Extra.Keys) {
            $parameters[$key] = $Extra[$key]
        }

        $output = @(& $scriptPath @parameters 6>$null)

        $output.RelationshipId | Should -Be @('rel-configured')
    }

    It 'returns a successful empty inventory in the configured-only scope when only unconfigured tenants have relationships' {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-unconfigured'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = '00000000-0000-0000-0000-0000000000f4'
                governedTenantName = 'Other Tenant'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-other'; version = '1' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            ConfiguredMembersOnly = $true
            InventoryContract   = $true
            RelationshipStatus  = 'Active'
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        $output = @(& $scriptPath @parameters 6>$null)

        $output.Count | Should -Be 0
    }

    It 'returns an unconfigured tenant in the default Master scope with a configuration state' {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-unconfigured'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = '00000000-0000-0000-0000-0000000000f4'
                governedTenantName = 'Other Tenant'
                status             = 'active'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-other'; version = '1' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
        $parameters = @{
            GoverningTenantFqdn = 'master.example.com'
            ConfigurationPath   = $global:ToolkitTest.ConfigFile
            InventoryContract   = $true
            RelationshipStatus  = 'Active'
            EngineModulePath    = $global:ToolkitTest.EngineFolder
        }

        $output = @(& $scriptPath @parameters 6>$null)

        $output.Count | Should -Be 1
        $output[0].RelationshipId | Should -BeExactly 'rel-unconfigured'
        $output[0].MemberConfigurationState | Should -BeExactly 'Nicht konfiguriert'
        $output[0].GovernedTenantId | Should -BeExactly '00000000-0000-0000-0000-0000000000f4'
        $output[0].GovernedTenantName | Should -BeExactly 'Other Tenant'
        $output[0].TemplateExists | Should -BeFalse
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

    It 'normalizes one configured Member by canonical governedTenantId and preserves a scalar FQDN' {
        $global:ToolkitTest.CustomRelationships = @(
            [pscustomobject]@{
                id                 = 'rel-member'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                governedTenantName = 'Member002'
                status             = 'terminated'
                createdDateTime    = '2026-10-01T08:00:00Z'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-deleted'; version = '1' }
            }
            [pscustomobject]@{
                id                 = 'rel-same-name-other-tenant'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = '00000000-0000-0000-0000-0000000000f4'
                governedTenantName = 'Member002'
                status             = 'terminated'
                policySnapshot     = [pscustomobject]@{ policyId = 'tpl-deleted'; version = '1' }
            }
        )
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'

        $output = @(
            & $scriptPath `
                -GoverningTenantFqdn 'master.example.com' `
                -ConfigurationPath $global:ToolkitTest.ConfigFile `
                -GovernedTenantFqdn 'member.example.com' `
                -InventoryContract `
                -RelationshipStatus 'Terminated' `
                -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $output.Count | Should -Be 1
        $output[0].RelationshipId | Should -BeExactly 'rel-member'
        $output[0].GovernedTenantId | Should -BeExactly $global:ToolkitTest.MemberId
        $output[0].MemberTenantFqdn | Should -BeExactly 'member.example.com'
        $output[0].PolicyTemplateDisplayName | Should -BeExactly 'Nicht mehr vorhanden'
        $output[0].Status | Should -BeExactly 'terminated'
    }

    It 'runs Compare-GovernanceRelationship.ps1 read-only in Master001 and classifies Missing and Orphan accurately' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Compare-GovernanceRelationship.ps1'
        Mock Show-GovernanceOperationCompletion {}
        $results = @(& $scriptPath -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null)

        $results.Count | Should -Be 1
        $results[0].Member | Should -BeExactly 'member.example.com'
        $results[0].Prefix | Should -BeExactly 'Bnk'
        $results[0].PSObject.Properties['AssessmentState'] | Should -BeNullOrEmpty
        $results[0].PSObject.Properties['Assessments'] | Should -BeNullOrEmpty
        @($results[0].Reconciliation.Missing).Count | Should -Be 1
        @($results[0].Reconciliation.Orphan).Count | Should -Be 1
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }) | Should -BeNullOrEmpty
        Should -Invoke Show-GovernanceOperationCompletion -Times 0 -Exactly
    }

    It 'runs the direct assessment contract with only comparison scopes and one read of each inventory' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Compare-GovernanceRelationship.ps1'
        $configured = Get-Content -LiteralPath $global:ToolkitTest.ConfigFile -Raw | ConvertFrom-Json
        $configured.tenantGroupBank[0] | Add-Member -MemberType NoteProperty -Name 'memberName' -Value 'Member002'
        [System.IO.File]::WriteAllText(
            $global:ToolkitTest.ConfigFile,
            ($configured | ConvertTo-Json -Depth 10),
            [System.Text.UTF8Encoding]::new($false)
        )
        $comparisonJwt = New-ToolkitTestJwt -Claims @{
            tid  = $global:ToolkitTest.MasterId
            upn  = 'admin@master.example.com'
            scp  = ($script:ComparisonReadMasterRequiredScopes -join ' ')
            wids = @($global:ToolkitTest.TgaRoleId)
            iat  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            exp  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
        }
        $global:ToolkitTest.FakeEngine.Msal.Tokens[$global:ToolkitTest.MasterId] = $comparisonJwt
        $global:ToolkitTest.CustomMasterRequests = @(
            [pscustomobject]@{
                id                 = 'req-assessment'
                governingTenantId  = $global:ToolkitTest.MasterId
                governedTenantId   = $global:ToolkitTest.MemberId
                status             = 'pending'
                expirationDateTime = [DateTime]::UtcNow.AddDays(2).ToString('o')
                policySnapshot     = [pscustomobject]@{
                    policyId                               = 'tpl-bnk-01'
                    version                                = '2'
                    delegatedAdministrationRoleAssignments = @()
                    multiTenantApplicationsToProvision     = @()
                }
            }
        )
        Mock Write-GovernanceMaintenanceAssessmentSummary {}

        $results = @(
            & $scriptPath `
                -GoverningTenantFqdn 'master.example.com' `
                -ConfigurationPath $global:ToolkitTest.ConfigFile `
                -AssessmentContract `
                -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        )

        $results.Count | Should -Be 1
        $results[0].AssessmentState | Should -BeExactly 'Maintenance'
        $results[0].MaintenanceEligible | Should -BeTrue
        $results[0].MemberName | Should -BeExactly 'Member002'
        $results[0].MemberTenantFqdn | Should -BeExactly 'member.example.com'
        $results[0].MemberTenantId | Should -BeExactly $global:ToolkitTest.MemberId
        $results[0].Templates[0].Description | Should -BeExactly 'Bank-Policy'
        $templateAssessment = @(
            $results[0].Assessments | Where-Object { $_.TemplateId -eq 'tpl-bnk-01' }
        )[0]
        $templateAssessment.RelationshipState | Should -BeExactly 'Missing'
        $templateAssessment.RequestState | Should -BeExactly 'Pending'
        $templateAssessment.MemberName | Should -BeExactly 'Member002'
        $templateAssessment.MemberTenantFqdn | Should -BeExactly 'member.example.com'
        $templateAssessment.MemberTenantId | Should -BeExactly $global:ToolkitTest.MemberId
        $templateAssessment.PendingRequestIds | Should -Be @('req-assessment')
        $templateAssessment.Requests[0].OriginalObject.id | Should -BeExactly 'req-assessment'
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/settings*' }).Count |
            Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/governanceInvitations*' }).Count |
            Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/governanceRelationships*' }).Count |
            Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/governancePolicyTemplates*' }).Count |
            Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/governanceRequests*' }).Count |
            Should -Be 1
        Should -Invoke Write-GovernanceMaintenanceAssessmentSummary -Times 1 -Exactly
    }

    It 'runs visible option 5 update script with targeted auth, no Settings or Invitation calls, and verified output' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Update-GovernanceRelationship.ps1'
        $updateJwt = New-ToolkitTestJwt -Claims @{
            tid  = $global:ToolkitTest.MasterId
            upn  = 'admin@master.example.com'
            scp  = ($script:MaintenanceUpdateMasterRequiredScopes -join ' ')
            wids = @($global:ToolkitTest.TgaRoleId)
            iat  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
            exp  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
        }
        $global:ToolkitTest.FakeEngine.Msal.Tokens[$global:ToolkitTest.MasterId] = $updateJwt
        $global:ToolkitTest.CustomMasterRequests = @()
        Mock Write-GovernanceMaintenanceUpdateSummary {}
        Mock Read-GovernanceUpdatePlanDecision {
            throw 'Confirm:$false must suppress the interactive plan prompt.'
        }
        Mock Get-GovernanceRequest {
            if ($Kind -eq 'Member') {
                return ConvertTo-GovernanceRequestObject -Item ([pscustomobject]@{
                        id                 = 'req-open-01'
                        governingTenantId  = $global:ToolkitTest.MasterId
                        governedTenantId   = $global:ToolkitTest.MemberId
                        status             = 'pending'
                        expirationDateTime = [DateTime]::UtcNow.AddDays(1).ToString('o')
                        policySnapshot     = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
                    })
            }

            return @()
        }

        $results = @(
            & $scriptPath `
                -GoverningTenantFqdn 'master.example.com' `
                -ConfigurationPath $global:ToolkitTest.ConfigFile `
                -EngineModulePath $global:ToolkitTest.EngineFolder `
                -Confirm:$false 6>$null
        )

        $results.Count | Should -Be 1
        $results[0].Status | Should -BeExactly 'Updated'
        $results[0].AssessmentState | Should -BeExactly 'Maintenance'
        $results[0].RequestsCreated | Should -Be 1
        $results[0].RequestsAccepted | Should -Be 1
        $results[0].RelationshipsVerified | Should -Be 1
        $results[0].RequestsStillPending | Should -Be 0
        $verified = @($results[0].Items | Where-Object { $_.State -eq 'Accepted_Verified' })
        $verified.Count | Should -Be 1
        $verified[0].RequestId | Should -Not -BeNullOrEmpty
        $verified[0].RequestApiVersion | Should -BeIn @('v1.0', 'beta')
        $verified[0].PlanState | Should -BeExactly 'Missing_NoRequest'
        $verified[0].TransitionType | Should -BeExactly 'CreatedNewRelationship'
        @($verified[0].InitialRelationshipIds).Count | Should -Be 0
        @($verified[0].FinalRelationshipIds).Count | Should -Be 1
        $results[0].PlanConsistent | Should -BeTrue
        $results[0].MemberTenantFqdn | Should -BeExactly 'member.example.com'
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @(
            $global:ToolkitTest.MasterId
            $global:ToolkitTest.MemberId
        )
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Url -like '*/tenantGovernance/settings*' -or
                $_.Url -like '*/tenantGovernance/governanceInvitations*'
            }).Count | Should -Be 0
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'POST' -and $_.Url -like '*/tenantGovernance/governanceRequests'
            }).Count | Should -Be 1
        @($global:ToolkitTest.GraphCalls | Where-Object {
                $_.Method -eq 'PATCH' -and $_.Url -like '*/tenantGovernance/governanceRequests/*'
            }).Count | Should -Be 1
        Should -Invoke Write-GovernanceMaintenanceUpdateSummary -Times 1 -Exactly
    }

    It 'plans option 5 under WhatIf without Member authentication or Graph writes' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Update-GovernanceRelationship.ps1'
        Mock Write-GovernanceMaintenanceUpdateSummary {}
        Mock Read-GovernanceUpdatePlanDecision {
            throw 'WhatIf must not open the interactive plan prompt.'
        }

        $results = @(
            & $scriptPath `
                -GoverningTenantFqdn 'master.example.com' `
                -ConfigurationPath $global:ToolkitTest.ConfigFile `
                -EngineModulePath $global:ToolkitTest.EngineFolder `
                -WhatIf 6>$null
        )

        $results.Count | Should -Be 1
        $results[0].Status | Should -BeExactly 'PendingApproval'
        $results[0].RequestsCreated | Should -Be 0
        $results[0].PlanConsistent | Should -BeTrue
        @($results[0].Items | Where-Object { -not [string]::IsNullOrEmpty([string] $_.TransitionType) }).Count |
            Should -Be 0
        @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
        @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count |
            Should -Be 0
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
            LegacyCandidateTermination = $true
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
            LegacyCandidateTermination = $true
        }

        $result = & $scriptPath @parameters 6>$null

        $result.Terminated | Should -Be 1
        $result.Declined | Should -Be 0
        $global:OperatorInputParameters | Should -Not -Contain 'RelationshipId'
        Should -Invoke Read-TerminationAnswer -Times 1 -Exactly
    }

    It 'requires 8-character typed confirmation per relationship in Remove-GovernanceRelationshipCandidate.ps1 and terminates nothing with -Confirm:$false or non-eligible IDs' {
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationshipCandidate.ps1'

        $confirmOffResult = & $scriptPath -LegacyCandidateTermination -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('orphan99-0000-0000-0000-000000000099') -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null
        $confirmOffResult.Terminated | Should -Be 0
        $global:ToolkitTest.RelationshipTerminated | Should -BeFalse
        $confirmOffResult.PSObject.Properties.Name |
            Should -Be @('Member', 'Status', 'Terminated', 'Failed', 'Skipped', 'Declined', 'Message')

        Mock Get-TerminationPromptMode { return 'Ask' }
        Mock Read-TerminationAnswer { return 'orphan99' }

        $nonEligibleResult = & $scriptPath -LegacyCandidateTermination -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('relcarrier-0000-0000-0000-000000000002') -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $nonEligibleResult.Terminated | Should -Be 0
        $nonEligibleResult.Skipped | Should -Be 1
        $global:ToolkitTest.RelationshipTerminated | Should -BeFalse

        $terminatedResult = & $scriptPath -LegacyCandidateTermination -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('orphan99-0000-0000-0000-000000000099') -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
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

        $declinedOutcome = & $scriptPath -LegacyCandidateTermination -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -RelationshipId @('orphan99-0000-0000-0000-000000000099') -EngineModulePath $global:ToolkitTest.EngineFolder 6>$null
        $declinedOutcome.Terminated | Should -Be 0
        $declinedOutcome.Declined | Should -Be 1
        $declinedOutcome.Status | Should -BeExactly 'Ready'
        $global:ToolkitTest.RelationshipTerminated | Should -BeFalse
        Should -Invoke Read-TerminationAnswer -Times 1 -Exactly
    }

    Context 'visible option [6] default cleanup path of Remove-GovernanceRelationshipCandidate.ps1' {
        BeforeEach {
            $script:CleanupScriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Remove-GovernanceRelationshipCandidate.ps1'
            $script:LiveOrphanId = 'c93dc7e9-3086-4468-8c25-64016d410377'
            $script:LiveOrphanPolicyId = 'a1df24b0-bd55-4bd4-875b-4c160de5bf56'
            $script:LiveOtherGroupId = 'e9527583-b988-480b-95a3-0046de607312'
            $script:LiveOtherGroupPolicyId = 'e403fe2e-18cb-4e2e-b8d5-c9888e0f8d57'
            $cleanupJwt = New-ToolkitTestJwt -Claims @{
                tid  = $global:ToolkitTest.MasterId
                upn  = 'admin@master.example.com'
                scp  = ($script:ComparisonReadMasterRequiredScopes -join ' ')
                wids = @($global:ToolkitTest.TgaRoleId)
                iat  = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
                exp  = [DateTimeOffset]::UtcNow.AddHours(1).ToUnixTimeSeconds()
            }
            $global:ToolkitTest.FakeEngine.Msal.Tokens[$global:ToolkitTest.MasterId] = $cleanupJwt
            $global:ToolkitTest.CustomMasterRequests = @()
            $global:ToolkitTest.ExtraTemplates = @(
                [pscustomobject]@{
                    id                                     = $script:LiveOtherGroupPolicyId
                    displayName                            = 'App-Tier1-Demo-AppTemplate-01'
                    description                            = 'Template einer anderen Gruppe'
                    version                                = '1'
                    delegatedAdministrationRoleAssignments = @()
                    multiTenantApplicationsToProvision     = @()
                }
            )

            # Member001 nach dem Live-Lauf: das Orphan c93dc7e9, die OtherGroup-Beziehung e9527583 und die Trägerbeziehung.
            $newCleanupRelationship = {
                param(
                    [string] $Id,
                    [string] $PolicyId,
                    [string] $CreatedType,
                    [object[]] $RoleTemplate
                )

                [pscustomobject]@{
                    id                 = $Id
                    governingTenantId  = $global:ToolkitTest.MasterId
                    governedTenantId   = $global:ToolkitTest.MemberId
                    governedTenantName = 'Member Bank'
                    status             = 'active'
                    createdType        = $CreatedType
                    creationDateTime   = '2026-01-15T10:00:00Z'
                    policySnapshot     = [pscustomobject]@{
                        policyId                               = $PolicyId
                        version                                = '1'
                        governedTenantCanTerminate             = $true
                        delegatedAdministrationRoleAssignments = @(
                            [pscustomobject]@{
                                group            = [pscustomobject]@{ id = 'group-helpdesk' }
                                groupDisplayName = 'GDAP-Helpdesk'
                                roleTemplates    = @($RoleTemplate)
                            }
                        )
                        multiTenantApplicationsToProvision     = @()
                    }
                }
            }
            $helpdeskRole = [pscustomobject]@{ id = '00000000-0000-0000-0000-0000000000e9'; name = 'Helpdesk Administrator' }
            $carrierRoles = @(
                [pscustomobject]@{ id = $global:ToolkitTest.TgaRoleId; name = 'Tenant Governance Administrator' }
                [pscustomobject]@{ id = $global:ToolkitTest.RelAdminRoleId; name = 'Tenant Governance Relationship Administrator' }
            )
            $global:ToolkitTest.CustomRelationships = @(
                & $newCleanupRelationship $script:LiveOrphanId $script:LiveOrphanPolicyId 'approvedByAdmin' @($helpdeskRole)
                & $newCleanupRelationship $script:LiveOtherGroupId $script:LiveOtherGroupPolicyId 'approvedByAdmin' @($helpdeskRole)
                & $newCleanupRelationship 'relcarrier-0000-0000-0000-000000000002' 'other-carrier' 'addOnTenant' $carrierRoles
            )
            $script:CleanupParameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $global:ToolkitTest.ConfigFile
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
        }

        It 'shows only the plan under <Mode> with Master-only reads, no Member authentication and no PATCH' -TestCases @(
            @{ Mode = 'WhatIf'; Switch = @{ WhatIf = $true }; Outcome = 'WhatIf' }
            @{ Mode = 'Confirm:$false'; Switch = @{ Confirm = $false }; Outcome = 'ConfirmationRequired' }
            @{ Mode = 'a non-interactive session'; Switch = @{}; Outcome = 'ConfirmationRequired' }
        ) {
            Mock Test-InteractiveHost { return $false }
            Mock Read-GovernanceCleanupPlanDecision { throw 'Ohne Modus Ask wird keine Planfreigabe angefragt.' }
            Mock Read-GovernanceCleanupCandidateConfirmation { throw 'Ohne Modus Ask wird kein Kandidat bestätigt.' }
            $parameters = $script:CleanupParameters.Clone()

            foreach ($key in $Switch.Keys) {
                $parameters[$key] = $Switch[$key]
            }

            $results = @(& $script:CleanupScriptPath @parameters 6>$null)

            $results.Count | Should -Be 1
            $results[0].Status | Should -BeExactly $Outcome
            $results[0].MemberTenantFqdn | Should -BeExactly 'member.example.com'
            $results[0].TemplateInventoryComplete | Should -BeTrue
            $candidates = @($results[0].Items | Where-Object { $_.Category -eq 'Candidate' })
            $candidates.Count | Should -Be 1
            $candidates[0].RelationshipId | Should -BeExactly $script:LiveOrphanId
            $candidates[0].CandidateType | Should -BeExactly 'Orphan'
            $candidates[0].Outcome | Should -BeExactly $Outcome
            $candidates[0].ConfirmationDecision | Should -BeExactly 'NotRequested'
            $otherGroup = @($results[0].Items | Where-Object { $_.RelationshipId -eq $script:LiveOtherGroupId })
            $otherGroup.Count | Should -Be 1
            # Das handgefertigte Template 'App-Tier1-Demo-AppTemplate-01' ist nicht nachverfolgt. Die Beziehung ist
            # aktuell und deshalb kein Bereinigungskandidat; sie wird nie beendet.
            $otherGroup[0].Category | Should -BeExactly 'NotApplicable'
            $otherGroup[0].EligibilityReason | Should -Match 'aktuelle Template-Version'
            $otherGroup[0].CandidateType | Should -BeExactly ''
            @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -match '/governance(Relationships|PolicyTemplates)/[^/?]+$' }).Count |
                Should -Be 0
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/governanceRelationships*' }).Count |
                Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*/tenantGovernance/governancePolicyTemplates*' }).Count |
                Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object {
                    $_.Url -like '*/tenantGovernance/settings*' -or $_.Url -like '*/tenantGovernance/governanceInvitations*'
                }).Count | Should -Be 0
            $global:ToolkitTest.RelationshipTerminated | Should -BeFalse
            Should -Invoke Read-GovernanceCleanupPlanDecision -Times 0 -Exactly
            Should -Invoke Read-GovernanceCleanupCandidateConfirmation -Times 0 -Exactly
        }

        It 'terminates only the typed-confirmed Orphan c93dc7e9 with one exact PATCH and never the OtherGroup relationship e9527583' {
            Mock Get-TerminationPromptMode { return 'Ask' }
            Mock Read-GovernanceCleanupPlanDecision { return 'Continue' }
            Mock Read-GovernanceCleanupCandidateConfirmation {
                [pscustomobject]@{ Decision = 'Confirm'; Value = ([string] $Item.RelationshipId).Substring(0, 8); Attempts = 1 }
            }
            $parameters = $script:CleanupParameters

            $results = @(& $script:CleanupScriptPath @parameters 6>$null)

            $results.Count | Should -Be 1
            $member = $results[0]
            $member.Status | Should -BeExactly 'Terminated'
            $member.CandidatesFound | Should -Be 1
            $member.CandidatesConfirmed | Should -Be 1
            $member.CandidatesVerified | Should -Be 1
            $member.Terminated | Should -Be 1
            $member.LegacyStatus | Should -BeExactly 'Ready'
            $member.AuthenticationIdentity | Should -BeExactly 'admin@master.example.com (Delegation)'
            $candidate = @($member.Items | Where-Object { $_.Category -eq 'Candidate' })[0]
            $candidate.RelationshipId | Should -BeExactly $script:LiveOrphanId
            $candidate.Outcome | Should -BeExactly 'TerminatedVerified'
            $candidate.ConfirmationDecision | Should -BeExactly 'Confirmed'
            $candidate.ConfirmationValue | Should -BeExactly 'c93dc7e9'
            $candidate.RevalidationStatus | Should -BeExactly 'Confirmed'
            $candidate.TerminationRequestStatus | Should -BeExactly 'Accepted'
            $candidate.VerificationStatus | Should -BeExactly 'Verified'
            $candidate.FinalRelationshipStatus | Should -BeExactly 'terminated'
            $candidate.PatchStatusCode | Should -Be 204
            $candidate.PatchRequestId | Should -BeExactly 'toolkit-patch-request-01'
            @($member.Items | Where-Object { $_.RelationshipId -eq $script:LiveOtherGroupId })[0].EligibilityReason |
                Should -Match 'aktuelle Template-Version'

            $patches = @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -eq 'PATCH' })
            $patches.Count | Should -Be 1
            $patches[0].TenantId | Should -BeExactly $global:ToolkitTest.MemberId
            $patches[0].Url | Should -BeExactly "https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRelationships/$($script:LiveOrphanId)"
            ($patches[0].Body | ConvertFrom-Json).status | Should -BeExactly 'terminated'
            $patches[0].Headers['client-request-id'] | Should -BeExactly $candidate.PatchClientRequestId
            @($global:ToolkitTest.TerminatedRelationshipIds) | Should -Be @($script:LiveOrphanId)
            # Im Member gibt es nur den PATCH: keine Settings-, Einladungs-, Request- oder PIM-Probe.
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.TenantId -eq $global:ToolkitTest.MemberId }).Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object {
                    $_.TenantId -eq $global:ToolkitTest.MasterId -and
                    $_.Url -like "*/governancePolicyTemplates/$($script:LiveOrphanPolicyId)"
                }).Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object {
                    $_.TenantId -eq $global:ToolkitTest.MasterId -and
                    $_.Url -like "*/governanceRelationships/$($script:LiveOrphanId)"
                }).Count | Should -BeGreaterOrEqual 3
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like "*$($script:LiveOtherGroupId)*" }).Count | Should -Be 0
            @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId, $global:ToolkitTest.MemberId)
            Should -Invoke Read-GovernanceCleanupPlanDecision -Times 1 -Exactly
            Should -Invoke Read-GovernanceCleanupCandidateConfirmation -Times 1 -Exactly -ParameterFilter {
                $Item.RelationshipId -eq 'c93dc7e9-3086-4468-8c25-64016d410377'
            }
        }

        It 'aborts on [A] after the plan without Member authentication or PATCH' {
            Mock Get-TerminationPromptMode { return 'Ask' }
            Mock Read-GovernanceCleanupPlanDecision { return 'Abort' }
            Mock Read-GovernanceCleanupCandidateConfirmation { throw '[A] darf zu keiner Einzelbestätigung führen.' }
            $parameters = $script:CleanupParameters

            $results = @(& $script:CleanupScriptPath @parameters 6>$null)
            $candidate = @($results[0].Items | Where-Object { $_.Category -eq 'Candidate' })[0]

            $results[0].Status | Should -BeExactly 'Stopped'
            $candidate.Outcome | Should -BeExactly 'NotAttempted'
            $candidate.OutcomeReasonCode | Should -BeExactly 'PlanAborted'
            @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId)
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            Should -Invoke Read-GovernanceCleanupCandidateConfirmation -Times 0 -Exactly
        }

        It 'keeps a declined candidate active: the Member is authenticated but nothing is sent there' {
            Mock Get-TerminationPromptMode { return 'Ask' }
            Mock Read-GovernanceCleanupPlanDecision { return 'Continue' }
            Mock Read-GovernanceCleanupCandidateConfirmation { [pscustomobject]@{ Decision = 'Decline'; Value = ''; Attempts = 1 } }
            $parameters = $script:CleanupParameters

            $results = @(& $script:CleanupScriptPath @parameters 6>$null)
            $candidate = @($results[0].Items | Where-Object { $_.Category -eq 'Candidate' })[0]

            $results[0].Status | Should -BeExactly 'Declined'
            $results[0].Declined | Should -Be 1
            $candidate.Outcome | Should -BeExactly 'SkippedByOperator'
            $candidate.ConfirmationDecision | Should -BeExactly 'Declined'
            $candidate.TerminationRequestStatus | Should -BeExactly 'NotSubmitted'
            @($global:ToolkitTest.ConnectedTenants) | Should -Be @($global:ToolkitTest.MasterId, $global:ToolkitTest.MemberId)
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.TenantId -eq $global:ToolkitTest.MemberId }).Count | Should -Be 0
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Method -ne 'GET' }).Count | Should -Be 0
            $global:ToolkitTest.RelationshipTerminated | Should -BeFalse
        }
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

    It 'maps an operator-aborted post-PIM propagation to PendingOnboarding without a technical Error' {
        $masterSession = [pscustomobject]@{
            Engine     = $global:ToolkitTest.FakeEngine
            Kind       = 'Master'
            TenantFqdn = 'master.example.com'
            TenantId   = $global:ToolkitTest.MasterId
        }
        $candidate = New-GovernanceOnboardingCandidate -MemberName 'Member Bank' -MemberTenantFqdn 'member.example.com' -MemberTenantId $global:ToolkitTest.MemberId -Status 'PendingOnboarding' -PendingInitialRequestCount 1
        $plan = [pscustomobject]@{
            Candidate       = $candidate
            Templates       = @([pscustomobject]@{ Id = 'tpl-1'; DisplayName = 'Bnk-Tier1-01'; Version = 2 })
            Invitations     = @()
            ValidInvitation = $null
            PendingRequests = @([pscustomobject]@{ Id = 'req-1'; PolicyId = 'tpl-1'; Status = 'pending' })
            Relationships   = @()
            Group           = 'tenantGroupBank'
            Prefix          = 'Bnk'
        }
        Mock Get-GovernanceOnboardingPlan { $plan }
        Mock Invoke-MemberGovernanceOperation {
            $exception = [System.InvalidOperationException]::new('PIM-Rolle wartet auf Tokenpropagation.')
            $exception.Data['GovernanceRolePropagationPending'] = $true
            $exception.Data['GovernanceReason'] = 'RolePropagationPending'
            $exception.Data['GovernanceFriendlyMessage'] = 'PIM-Rolle wartet auf Tokenpropagation.'
            $exception.Data['GovernanceTokenMetadata'] = [pscustomobject]@{
                TenantId              = $global:ToolkitTest.MemberId
                Account               = 'admin@member.example.com'
                RoleName              = 'Tenant Governance Administrator'
                PimActivationId       = 'activation-pending'
                PimActivationStatus   = 'Provisioned'
                RefreshAttempt        = 1
                MaximumRefreshAttempts = 3
            }
            throw $exception
        }

        $result = @(
            Use-GovernanceSession -Session $masterSession -ScriptBlock {
                Invoke-GovernanceTenantOnboardingBatch -MasterSession $masterSession -Engine $global:ToolkitTest.FakeEngine -GoverningTenantFqdn 'master.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -GovernedTenantFqdn 'member.example.com' -TimeoutSeconds 120 -Confirm:$false
            }
        )

        $result.Count | Should -Be 1
        $result[0].Status | Should -BeExactly 'PendingOnboarding'
        $result[0].Reason | Should -BeExactly 'RolePropagationPending'
        $result[0].Error | Should -BeNullOrEmpty
        $result[0].AuthenticationIdentity | Should -BeExactly 'admin@member.example.com'
        @($result[0].Diagnostics)[0].PimActivationId | Should -BeExactly 'activation-pending'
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

    It 'returns PendingOnboarding with RolePropagationPending from the direct focused script' {
        $global:ToolkitTest.CustomRelationships = @()
        Mock Invoke-MemberGovernanceOperation {
            $exception = [System.InvalidOperationException]::new('PIM-Rolle fehlt noch im Token; direkte nicht interaktive Ausführung wartet.')
            $exception.Data['GovernanceRolePropagationPending'] = $true
            $exception.Data['GovernanceReason'] = 'RolePropagationPending'
            $exception.Data['GovernanceFriendlyMessage'] = 'PIM-Rolle fehlt noch im Token.'
            $exception.Data['GovernanceTokenMetadata'] = [pscustomobject]@{
                Account          = 'admin@member.example.com'
                TenantId         = $global:ToolkitTest.MemberId
                PimActivationId  = 'activation-direct'
                RefreshAttempt   = 1
            }
            throw $exception
        }
        $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Invoke-GovernanceTenantOnboarding.ps1'

        $result = & $scriptPath -GoverningTenantFqdn 'master.example.com' -GovernedTenantFqdn 'member.example.com' -ConfigurationPath $global:ToolkitTest.ConfigFile -EngineModulePath $global:ToolkitTest.EngineFolder -Confirm:$false 6>$null

        $result.Status | Should -BeExactly 'PendingOnboarding'
        $result.Reason | Should -BeExactly 'RolePropagationPending'
        $result.Error | Should -BeNullOrEmpty
        $result.AuthenticationIdentity | Should -BeExactly 'admin@member.example.com'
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
}

Describe 'Fixed Atruvia PIM activation duration' {
    It 'removes the interactive duration reader from the runtime' {
        Get-Command -Name Read-GovernanceToolkitPimDurationHours -CommandType Function -ErrorAction SilentlyContinue |
            Should -BeNullOrEmpty
        $launcherTokens = $null
        $launcherErrors = $null
        $launcherAst = [System.Management.Automation.Language.Parser]::ParseFile(
            $script:LauncherPath,
            [ref] $launcherTokens,
            [ref] $launcherErrors
        )
        @(
            $launcherAst.FindAll({
                param($node)
                $node -is [System.Management.Automation.Language.CommandAst] -and
                $node.GetCommandName() -eq 'Read-GovernanceToolkitPimDurationHours'
            }, $true)
        ).Count | Should -Be 0
    }

    It 'uses one central 120-minute duration and derives two hours' {
        $script:GovernanceRoleActivationDurationMinutes | Should -Be 120
        $script:GovernanceRoleActivationDurationMinutes / 60 | Should -Be 2
    }

    It 'keeps only the deprecated compatibility values 2 and 120 bindable' {
        $launcher = Get-Command -Name $script:LauncherPath
        $launcher.Parameters['RoleActivationDurationHours'].Attributes |
            Where-Object { $_ -is [System.Management.Automation.ValidateSetAttribute] } |
            ForEach-Object { $_.ValidValues } |
            Should -Contain '2'

        foreach ($scriptName in @(
                'Get-GovernanceTemplate.ps1'
                'Get-GovernanceRelationship.ps1'
                'Compare-GovernanceRelationship.ps1'
                'Update-GovernanceRelationship.ps1'
                'Remove-GovernanceRelationshipCandidate.ps1'
                'Invoke-GovernanceTenantOnboarding.ps1'
            )) {
            $command = Get-Command -Name (Join-Path $script:RelationshipsRoot $scriptName)
            $range = @($command.Parameters['RoleActivationDurationMinutes'].Attributes | Where-Object { $_ -is [System.Management.Automation.ValidateRangeAttribute] })[0]
            $range.MinRange | Should -Be 120
            $range.MaxRange | Should -Be 120
        }
    }

    It 'rejects any non-2 hour compatibility value during parameter binding' -ForEach @(1, 3, 8) {
        { & $script:LauncherPath -Action Q -RoleActivationDurationHours $_ -EngineModulePath C:\missing } |
            Should -Throw -ExpectedMessage '*RoleActivationDurationHours*'
    }

    It 'keeps the startup context at exactly two hours without a prompt' {
        $context = $script:StartupContext.PSObject.Copy()
        $context.RoleActivationDurationHours = [int] ($script:GovernanceRoleActivationDurationMinutes / 60)
        $context.RoleActivationDurationMinutes = [int] $script:GovernanceRoleActivationDurationMinutes

        $context.RoleActivationDurationHours | Should -Be 2
        $context.RoleActivationDurationMinutes | Should -Be 120
        $context.PSObject.Properties.Name | Should -Not -Contain 'RoleActivationDurationProvider'
    }
}

Describe 'Shared live inventory and read-only visibility (task 1)' {
    BeforeAll {
        # Fachskript [3] ausführen und Ausgabeobjekte von Konsolenzeilen trennen.
        $script:InvokeRelationshipScript = {
            param([hashtable] $Parameter)

            $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceRelationship.ps1'
            $captured = @(& $scriptPath @Parameter *>&1)

            [pscustomobject]@{
                Output = @($captured | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['RelationshipId'] })
                Lines  = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
            }
        }

        # Fachskript [2] ausführen und Ausgabeobjekte von Konsolenzeilen trennen.
        $script:InvokeTemplateScript = {
            param([hashtable] $Parameter)

            $scriptPath = Join-Path -Path $script:RelationshipsRoot -ChildPath 'Get-GovernanceTemplate.ps1'
            $captured = @(& $scriptPath @Parameter *>&1)

            [pscustomobject]@{
                Output = @($captured | Where-Object { $null -ne $_ -and $null -ne $_.PSObject.Properties['TemplateManagementState'] })
                Lines  = @((Get-CapturedConsoleLines -Output $captured) | ForEach-Object { $_.Trim() })
            }
        }

        # Konfigurationsdatei mit Gruppen schreiben.
        $script:WriteGovernanceConfiguration = {
            param([string] $Path, [hashtable] $Group)

            $configuration = [ordered]@{
                governanceTenantPrimaryDomain = 'master.example.com'
                tenantGroupBank               = @()
                tenantGroupInhouse            = @()
                tenantGroupResource           = @()
            }

            foreach ($name in $Group.Keys) {
                $configuration[$name] = @($Group[$name])
            }

            [System.IO.File]::WriteAllText($Path, ($configuration | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
        }
    }

    BeforeEach {
        Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue
        Reset-GovernanceRunState
        $tempRoot = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('gov-inventory-' + [guid]::NewGuid().ToString('N'))
        $engineFolder = Join-Path -Path $tempRoot -ChildPath 'AzureApiEngine'
        $null = New-Item -ItemType Directory -Path $engineFolder -Force

        foreach ($requiredFile in $script:EngineRequiredFiles) {
            $null = New-Item -ItemType File -Path (Join-Path -Path $engineFolder -ChildPath $requiredFile) -Force
        }

        $configFile = Join-Path -Path $tempRoot -ChildPath 'governanceRelationships.json'
        $memberGroup = @{
            tenantGroupBank = @(
                @{ tenantPrimaryDomain = 'member.example.com'; tenantId = $script:MemberId; memberName = 'Member002' }
            )
        }
        & $script:WriteGovernanceConfiguration -Path $configFile -Group $memberGroup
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
        $global:ToolkitTest = [pscustomobject]@{
            TempRoot            = $tempRoot
            EngineFolder        = $engineFolder
            ConfigFile          = $configFile
            MasterId            = $script:MasterId
            MemberId            = $script:MemberId
            TgaRoleId           = $script:TgaRoleId
            FakeEngine          = (New-FakeEngineWithTokens -TokensByTenant @{ $script:MasterId = $masterJwt })
            ConnectedTenants    = [System.Collections.Generic.List[string]]::new()
            GraphCalls          = [System.Collections.Generic.List[object]]::new()
            CustomRelationships = $null
            ExtraTemplates      = @()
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
            $state.GraphCalls.Add([pscustomobject]@{ TenantId = $TenantId; Method = $Method; Url = $Url; Body = $Body; Headers = $Headers })

            if ($Url -like '*/me*') {
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ id = '00000000-0000-0000-0000-0000000000c3'; userPrincipalName = 'admin@master.example.com' } })
            }

            if ($Url -like '*roleAssignmentScheduleInstances*') {
                $role = [pscustomobject]@{ id = $state.TgaRoleId; displayName = 'Tenant Governance Administrator' }
                $instance = [pscustomobject]@{ id = 'inst-1'; roleDefinitionId = $state.TgaRoleId; directoryScopeId = '/'; assignmentType = 'Assigned'; roleDefinition = $role }
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = @($instance) } })
            }

            if ($Url -like '*governancePolicyTemplates*') {
                $templates = @(
                    [pscustomobject]@{ id = 'tpl-bnk-01'; displayName = 'Bnk-Tier1-01'; version = '2'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
                    [pscustomobject]@{ id = 'default'; displayName = 'Default'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
                ) + @($state.ExtraTemplates | Where-Object { $null -ne $_ })
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = $templates } })
            }

            if ($Method -eq 'GET' -and $Url -like '*governanceRelationships*') {
                return @([pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = @($state.CustomRelationships) } })
            }

            throw "Unexpected Graph call in test: $Method $Url"
        }
    }

    AfterEach {
        Remove-Variable -Name GovernanceToolkitSessionContext -Scope Global -ErrorAction SilentlyContinue

        if ($null -ne $global:ToolkitTest -and $global:ToolkitTest.TempRoot) {
            Remove-Item -LiteralPath $global:ToolkitTest.TempRoot -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    Context 'Template states and option 2' {
        It 'classifies every template state globally and never removes untracked or faulty templates' {
            $templates = @(
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1' }
                [pscustomobject]@{ id = 'tpl-rss'; displayName = 'Rss-Tier2-02'; version = '1' }
                [pscustomobject]@{ id = 'tpl-bnk-b'; displayName = 'Bnk-Tier1-02'; version = '1' }
                [pscustomobject]@{ id = 'tpl-bnk-a'; displayName = 'Bnk-Tier1-01'; version = '1' }
                [pscustomobject]@{ id = 'tpl-atr'; displayName = 'Atr-Tier0-01'; version = '1' }
                [pscustomobject]@{ id = 'default'; displayName = 'Default'; version = '1' }
                [pscustomobject]@{ id = 'invalid/id'; displayName = 'Bnk-Tier3-01'; version = '1' }
                [pscustomobject]@{ id = 'len-2'; displayName = 'Bnk-Legacy'; version = '1' }
                [pscustomobject]@{ id = 'bad/id'; displayName = 'Hand made'; version = '1' }
                [pscustomobject]@{ displayName = 'No id' }
                $null
                'text'
            )
            $inventory = Get-GovernanceTemplateInventory -Template $templates
            $byId = @{}

            foreach ($entry in $inventory.Templates) {
                if (-not [string]::IsNullOrWhiteSpace([string] $entry.Id)) {
                    $byId[[string] $entry.Id] = $entry
                }
            }

            $byId['tpl-bnk-a'].TemplateManagementState | Should -BeExactly 'ManagedTemplate'
            $byId['tpl-atr'].ManagedGroup | Should -BeExactly 'tenantGroupInhouse'
            $byId['tpl-rss'].ManagedPrefix | Should -BeExactly 'Rss'
            $byId['default'].TemplateManagementState | Should -BeExactly 'DefaultTemplate'
            $byId['invalid/id'].TemplateManagementState | Should -BeExactly 'MalformedManagedTemplate'
            $byId['len-1'].TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
            $byId['len-2'].TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
            $byId['bad/id'].TemplateManagementState | Should -BeExactly 'UnknownTemplateData'
            $inventory.StateCounts['ManagedTemplate'] | Should -Be 4
            $inventory.StateCounts['UntrackedTemplate'] | Should -Be 2
            $inventory.StateCounts['DefaultTemplate'] | Should -Be 1
            $inventory.StateCounts['MalformedManagedTemplate'] | Should -Be 1
            $inventory.StateCounts['UnknownTemplateData'] | Should -Be 4
            $inventory.TemplatesRead | Should -Be 12
            @($inventory.Templates).Count | Should -Be 12
            $inventory.InvalidTemplateCount | Should -Be 5
            $inventory.TemplateInventoryComplete | Should -BeFalse
            $inventory.TemplateInventoryIssue | Should -Match '5 gelesene'
        }

        It 'gives a default template precedence over a managed name and keeps Malformed above Managed' {
            $default = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{ id = 'default'; displayName = 'Bnk-Tier0-01' })
            $malformed = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{ id = 'bad id'; displayName = 'Bnk-Tier0-01' })
            $managed = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{ id = 'tpl-1'; displayName = 'Bnk-Tier0-01' })
            $untracked = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{ id = 'tpl-2'; displayName = 'Demo-Tier0-01' })
            $unnamed = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{ id = 'tpl-3' })

            $default.TemplateManagementState | Should -BeExactly 'DefaultTemplate'
            $malformed.TemplateManagementState | Should -BeExactly 'MalformedManagedTemplate'
            $managed.TemplateManagementState | Should -BeExactly 'ManagedTemplate'
            $untracked.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
            $unnamed.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }

        It 'deduplicates repeated pages before counting and orders the inventory deterministically' {
            $templates = @(
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1' }
                [pscustomobject]@{ id = 'tpl-rss'; displayName = 'Rss-Tier2-02'; version = '1' }
                [pscustomobject]@{ id = 'TPL-BNK-A'; displayName = 'Bnk-Tier1-01'; version = '1' }
                [pscustomobject]@{ id = 'tpl-bnk-a'; displayName = 'Bnk-Tier1-01'; version = '1' }
                [pscustomobject]@{ id = 'tpl-atr'; displayName = 'Atr-Tier0-01'; version = '1' }
                [pscustomobject]@{ id = 'default'; displayName = 'Default'; version = '1' }
            )
            $first = Get-GovernanceTemplateInventory -Template $templates
            $second = Get-GovernanceTemplateInventory -Template @($templates[5], $templates[4], $templates[3], $templates[2], $templates[1], $templates[0])

            $first.TemplatesRead | Should -Be 5
            $first.StateCounts['ManagedTemplate'] | Should -Be 3
            @($first.Templates.DisplayName) | Should -Be @('Bnk-Tier1-01', 'Atr-Tier0-01', 'Rss-Tier2-02', 'Lennart-Handmade', 'Default')
            @($second.Templates.DisplayName) | Should -Be @($first.Templates.DisplayName)
            $first.TemplateById.ContainsKey('tpl-bnk-a') | Should -BeTrue
        }

        It 'counts other-group and untracked templates separately in the Get-ManagedTemplate statistic' {
            $statistic = @{}
            $raw = @(
                [pscustomobject]@{ id = 'bnk-1'; displayName = 'Bnk-Tier0-01'; version = '1' }
                [pscustomobject]@{ id = 'atr-1'; displayName = 'Atr-Tier0-01'; version = '1' }
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1' }
                [pscustomobject]@{ id = 'len-2'; displayName = 'Handmade Template'; version = '1' }
                [pscustomobject]@{ id = 'default'; displayName = 'Default'; version = '1' }
            )
            $session = New-GovernanceSession -Kind Master -Engine ([pscustomobject]@{}) -TenantFqdn 'master.example.com' -TenantId $script:MasterId -RequiredScopes @('User.Read')
            $found = @(Use-GovernanceSession -Session $session -ScriptBlock {
                    Get-ManagedTemplate -Prefix 'Bnk' -Template $raw -Statistic $statistic
                })

            $found.DisplayName | Should -Be @('Bnk-Tier0-01')
            $statistic['OtherGroup'] | Should -Be 1
            $statistic['UntrackedTemplate'] | Should -Be 2
            $statistic['DefaultSkipped'] | Should -Be 1
        }

        It 'names untracked templates in the template plan only when there are any' {
            $template = @([pscustomobject]@{ DisplayName = 'Bnk-Tier0-01'; Version = 1; Tier = 0; RoleCount = 1; ApplicationCount = 0 })
            $planParameters = @{
                Member    = 'member.example.com'
                Group     = 'tenantGroupBank'
                Prefix    = 'Bnk'
                Template  = $template
                Statistic = @{ Managed = 1; OtherGroup = 1; UnmanagedPrefix = 0; DefaultSkipped = 1 }
            }

            # Der Template-Plan ist eine fachliche Detailansicht und erscheint unabhängig von -Diagnostic nie auf der Konsole.
            $previousDiagnostic = $script:DiagnosticOutput
            $script:DiagnosticOutput = $true

            try {
                $without = @((Get-CapturedConsoleLines -Output (Write-TemplatePlan @planParameters *>&1)) | ForEach-Object { $_.Trim() })
                $planParameters.Statistic['UntrackedTemplate'] = 2
                $with = @((Get-CapturedConsoleLines -Output (Write-TemplatePlan @planParameters *>&1)) | ForEach-Object { $_.Trim() })
            }
            finally {
                $script:DiagnosticOutput = $previousDiagnostic
            }

            @($without | Where-Object { $_ -like '*nicht nachverfolgt*' }).Count | Should -Be 0
            # Die kompakte Operatorzeile nennt die Zahl nicht nachverfolgter Templates; die fachliche Detailtabelle
            # erscheint unabhängig von -Diagnostic nie auf der Konsole.
            @($with | Where-Object { $_ -like '*Template-Plan member.example.com*2 nicht nachverfolgt*' }).Count | Should -Be 1
            @($with | Where-Object { $_ -like 'Templates im Master für Präfix Bnk:*' }).Count | Should -Be 0
            @($with | Where-Object { $_ -like '*Member*Group*Prefix*Template*Version*Tier*Assignments*Applications*' }).Count | Should -Be 0
        }
        It 'shows the complete inventory with sections and counters in option 2 with -TemplateScope All' {
            $global:ToolkitTest.ExtraTemplates = @(
                [pscustomobject]@{ id = 'atr-1'; displayName = 'Atr-Tier0-01'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
            )
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                TemplateScope       = 'All'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            $result = & $script:InvokeTemplateScript -Parameter $parameters

            $result.Output.Id | Should -Be @('tpl-bnk-01', 'atr-1', 'len-1', 'default')
            ($result.Output | Where-Object Id -eq 'len-1').TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
            ($result.Output | Where-Object Id -eq 'default').TemplateManagementState | Should -BeExactly 'DefaultTemplate'
            $result.Lines | Should -Contain 'VERWALTET (Bnk/Atr/Rss)'
            $result.Lines | Should -Contain 'NICHT NACHVERFOLGT'
            $result.Lines | Should -Contain 'SYSTEM (default)'
            (Get-CounterItem $result.Lines) | Should -Contain 'Templates: 4'
            (Get-CounterItem $result.Lines) | Should -Contain 'Verwaltet: 2'
            (Get-CounterItem $result.Lines) | Should -Contain 'Nicht nachverfolgt: 1'
            (Get-CounterItem $result.Lines) | Should -Contain 'System: 1'
            @($result.Lines | Where-Object { $_ -like 'Nicht angezeigt*' }).Count | Should -Be 0
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*governancePolicyTemplates*' }).Count | Should -Be 1
        }

        It 'reports how many templates a prefix filter left out in the complete inventory' {
            $global:ToolkitTest.ExtraTemplates = @(
                [pscustomobject]@{ id = 'atr-1'; displayName = 'Atr-Tier0-01'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
            )
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                Prefix              = 'Bnk'
                TemplateScope       = 'All'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            $result = & $script:InvokeTemplateScript -Parameter $parameters

            $result.Output.Id | Should -Be @('tpl-bnk-01', 'len-1', 'default')
            (Get-CounterItem $result.Lines) | Should -Contain 'Verwaltet: 2'
            @($result.Lines | Where-Object { $_ -like '*Nicht angezeigt (Filter Präfix Bnk): 1 Template(s) - 1 Verwaltet (andere Gruppen).' }).Count | Should -Be 1
        }

        It 'reports how many templates a Member filter left out and resolves the group from the configuration' {
            $global:ToolkitTest.ExtraTemplates = @(
                [pscustomobject]@{ id = 'atr-1'; displayName = 'Atr-Tier0-01'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
            )
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $global:ToolkitTest.ConfigFile
                GovernedTenantFqdn  = 'member.example.com'
                TemplateScope       = 'All'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            $result = & $script:InvokeTemplateScript -Parameter $parameters

            $result.Output.Id | Should -Be @('tpl-bnk-01', 'len-1', 'default')
            @($result.Lines | Where-Object { $_ -like '*Nicht angezeigt (Filter Member member.example.com (Präfix Bnk)): 1 Template(s) - 1 Verwaltet (andere Gruppen).' }).Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*governancePolicyTemplates*' }).Count | Should -Be 1
        }
        It 'keeps the managed-only default and tells how many templates it did not show' {
            $global:ToolkitTest.ExtraTemplates = @(
                [pscustomobject]@{ id = 'atr-1'; displayName = 'Atr-Tier0-01'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
                [pscustomobject]@{ id = 'len-1'; displayName = 'Lennart-Handmade'; version = '1'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
            )
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            $result = & $script:InvokeTemplateScript -Parameter $parameters

            $result.Output.Id | Should -Be @('tpl-bnk-01', 'atr-1')
            $result.Lines | Should -Not -Contain 'TEMPLATE-INVENTAR'
            @($result.Lines | Where-Object { $_ -like '*Nicht angezeigt (Umfang Managed): 2 Template(s) - 1 Nicht nachverfolgt, 1 System. Mit -TemplateScope All erscheint das vollständige Inventar.' }).Count | Should -Be 1
        }
    }

    Context 'Option 3 relationship scope' {
        BeforeEach {
            $script:UnconfiguredTenantId = '00000000-0000-0000-0000-0000000000f4'
            $script:SnapshotBnk = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' }
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-member'; governingTenantId = $script:MasterId; governedTenantId = $script:MemberId; governedTenantName = 'Member002'; status = 'active'; createdType = 'approvedByAdmin'; policySnapshot = $script:SnapshotBnk }
                [pscustomobject]@{ id = 'rel-bnk'; governingTenantId = $script:MasterId; governedTenantId = $script:UnconfiguredTenantId; governedTenantName = 'Member001'; status = 'active'; createdType = 'approvedByAdmin'; policySnapshot = $script:SnapshotBnk }
                [pscustomobject]@{ id = 'rel-orphan'; governingTenantId = $script:MasterId; governedTenantId = $script:UnconfiguredTenantId; governedTenantName = 'Member001'; status = 'active'; createdType = 'approvedByAdmin'; policySnapshot = [pscustomobject]@{ policyId = 'tpl-deleted'; version = '1' } }
            )
            $script:RelationshipParameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $global:ToolkitTest.ConfigFile
                InventoryContract   = $true
                RelationshipStatus  = 'Active'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
        }

        It 'shows an unconfigured tenant and its orphan in the default Master scope with matching counters' {
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters
            $numberedRows = @($result.Lines | Where-Object { $_ -match '^\[\d+\.\d+\] ' })

            $result.Output.RelationshipId | Should -Be @('rel-member', 'rel-bnk', 'rel-orphan')
            @($result.Output | Where-Object MemberConfigurationState -eq 'Nicht konfiguriert').Count | Should -Be 2
            ($result.Output | Where-Object RelationshipId -eq 'rel-bnk').MemberName | Should -BeExactly 'Member001'
            ($result.Output | Where-Object RelationshipId -eq 'rel-bnk').MemberTenantFqdn | Should -BeNullOrEmpty
            ($result.Output | Where-Object RelationshipId -eq 'rel-orphan').TemplateExists | Should -BeFalse
            ($result.Output | Where-Object RelationshipId -eq 'rel-member').MemberName | Should -BeExactly 'Member002'
            $result.Lines | Should -Contain 'NICHT KONFIGURIERTE TENANTS'
            $result.Lines | Should -Contain "[1] Member001 | $($script:UnconfiguredTenantId)"
            $result.Lines | Should -Contain 'Beziehungen: 3 | Konfiguriert: 1 | Nicht konfiguriert: 2'
            @($result.Lines | Where-Object { $_ -like 'Davon:*' -or $_ -like 'Gefundene Beziehungen:*' }).Count | Should -Be 0
            $numberedRows.Count | Should -Be 3
            @($result.Lines | Where-Object { $_ -like '*| Nicht im Inventar' }).Count | Should -Be 1
            @($result.Lines | Where-Object { $_ -like 'Grund: Template nicht im Master-Template-Inventar*tpl-deleted*' }).Count | Should -Be 1
            @($result.Lines | Where-Object { $_ -like 'ID: rel-*' }).Count | Should -Be 3
            @($result.Lines | Where-Object { $_ -like 'FQDN:*' }).Count | Should -Be 0
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*governanceRelationships*' }).Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*governancePolicyTemplates*' }).Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*crossTenantInformation*' }).Count | Should -Be 0
        }

        It 'limits the scope to configured Members with -RelationshipScope ConfiguredMembers without removing them from the inventory' {
            $script:RelationshipParameters.RelationshipScope = 'ConfiguredMembers'
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $result.Output.RelationshipId | Should -Be @('rel-member')
            $result.Lines | Should -Not -Contain 'NICHT KONFIGURIERTE TENANTS'
            $result.Lines | Should -Contain 'Umfang: Nur Beziehungen konfigurierter Member | Filter: Aktiv'
        }

        It 'shows one configured Member without resolving any other configured FQDN' {
            $group = @{
                tenantGroupBank = @(
                    @{ tenantPrimaryDomain = 'member.example.com'; tenantId = $script:MemberId; memberName = 'Member002' }
                    @{ tenantPrimaryDomain = 'offline.example.com'; tenantId = ''; memberName = 'Offline' }
                )
            }
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'one-member.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $group
            $script:RelationshipParameters.ConfigurationPath = $configPath
            $script:RelationshipParameters.RelationshipScope = 'OneMember'
            $script:RelationshipParameters.GovernedTenantFqdn = 'member.example.com'
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $result.Output.RelationshipId | Should -Be @('rel-member')
            $result.Lines | Should -Contain '[1] Member002 | member.example.com'
            $result.Lines | Should -Contain "Tenant-ID: $($script:MemberId)"
            Should -Invoke Resolve-AzureTenantId -Times 0 -Exactly -ParameterFilter { $Tenant -eq 'offline.example.com' }
        }

        It 'does not abort on an unresolvable FQDN, keeps all data and reports it as a diagnostic' {
            $group = @{
                tenantGroupBank = @(
                    @{ tenantPrimaryDomain = 'member.example.com'; tenantId = $script:MemberId; memberName = 'Member002' }
                    @{ tenantPrimaryDomain = 'offline.example.com'; tenantId = ''; memberName = 'Offline' }
                )
            }
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'unresolvable.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $group
            $script:RelationshipParameters.ConfigurationPath = $configPath
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $result.Output.Count | Should -Be 3
            @($result.Lines | Where-Object { $_ -like '*DIAGNOSE' }).Count | Should -Be 1
            @($result.Lines | Where-Object { $_ -like '*Nicht aufgelöster konfigurierter Member: Offline | offline.example.com*' }).Count | Should -Be 1
            Should -Invoke Resolve-AzureTenantId -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'offline.example.com' }
        }

        It 'reports an ambiguous Member as ambiguous instead of assigning it to the first group' {
            $sharedId = '00000000-0000-0000-0000-0000000000cc'
            $group = @{
                tenantGroupBank    = @(@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = $sharedId; memberName = 'Twice Bank' })
                tenantGroupInhouse = @(@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = $sharedId; memberName = 'Twice Inhouse' })
            }
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'ambiguous.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $group
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-twice'; governingTenantId = $script:MasterId; governedTenantId = $sharedId; governedTenantName = 'Twice'; status = 'active'; policySnapshot = $script:SnapshotBnk }
            )
            $script:RelationshipParameters.ConfigurationPath = $configPath
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $result.Output.Count | Should -Be 1
            $result.Output[0].MemberConfigurationState | Should -BeExactly 'Mehrdeutig'
            $result.Output[0].MemberTenantFqdn | Should -BeExactly 'twice.example.com'
            $result.Lines | Should -Contain 'MEHRDEUTIGE KONFIGURATION'
            @($result.Lines | Where-Object { $_ -like '*Mehrdeutige Member-Konfiguration: twice.example.com*mehreren Tenant-Gruppen*' }).Count | Should -Be 1

            $script:RelationshipParameters.RelationshipScope = 'ConfiguredMembers'
            $scoped = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $scoped.Output.Count | Should -Be 1
        }

        It 'prefers the configured MemberName over the governedTenantName from Graph' {
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-member'; governingTenantId = $script:MasterId; governedTenantId = $script:MemberId; governedTenantName = 'Name from Graph'; status = 'active'; policySnapshot = $script:SnapshotBnk }
            )
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $result.Output[0].MemberName | Should -BeExactly 'Member002'
            $result.Output[0].GovernedTenantName | Should -BeExactly 'Name from Graph'
        }

        It 'treats tenant and template IDs case-insensitively and keeps a deterministic order' {
            $global:ToolkitTest.ExtraTemplates = @(
                [pscustomobject]@{ id = 'TPL-UPPER-01'; displayName = 'Bnk-Tier1-02'; version = '2'; delegatedAdministrationRoleAssignments = @(); multiTenantApplicationsToProvision = @() }
            )
            $upperMember = $script:MemberId.ToUpperInvariant()
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-b'; governingTenantId = $script:MasterId.ToUpperInvariant(); governedTenantId = $upperMember; governedTenantName = 'Member002'; status = 'active'; policySnapshot = [pscustomobject]@{ policyId = 'tpl-upper-01'; version = '2' } }
                [pscustomobject]@{ id = 'rel-a'; governingTenantId = $script:MasterId; governedTenantId = $script:MemberId; governedTenantName = 'Member002'; status = 'active'; policySnapshot = [pscustomobject]@{ policyId = 'tpl-upper-01'; version = '2' } }
            )
            $first = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters
            $second = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters

            $first.Output.RelationshipId | Should -Be @('rel-a', 'rel-b')
            @($first.Output | Where-Object { $_.MemberConfigurationState -eq 'Konfiguriert' -and $_.TemplateManagementState -eq 'ManagedTemplate' }).Count | Should -Be 2
            $second.Output.RelationshipId | Should -Be $first.Output.RelationshipId
        }

        It 'shows Member001 relationships under unconfigured tenants with the committed 6hys28 configuration' {
            $committedFolder = Join-Path -Path $script:RelationshipsRoot -ChildPath '6hys28.onmicrosoft.com'
            $copyFolder = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath '6hys28.onmicrosoft.com'
            $null = New-Item -ItemType Directory -Path $copyFolder -Force
            $copyFile = Join-Path -Path $copyFolder -ChildPath 'governanceRelationships.json'
            Copy-Item -LiteralPath (Join-Path -Path $committedFolder -ChildPath 'governanceRelationships.json') -Destination $copyFile
            $configuration = Get-Content -LiteralPath $copyFile -Raw | ConvertFrom-Json
            $configuration.governanceTenantPrimaryDomain = 'master.example.com'
            [System.IO.File]::WriteAllText($copyFile, ($configuration | ConvertTo-Json -Depth 10), [System.Text.UTF8Encoding]::new($false))
            $member001Id = '11111111-1111-1111-1111-111111111111'
            $member002Id = '22222222-2222-2222-2222-222222222222'
            $global:ToolkitTest | Add-Member -MemberType NoteProperty -Name SimulatedTenantIds -Value @{
                'master.example.com'            = $script:MasterId
                'm365x61557987.onmicrosoft.com' = $member002Id
            }
            Mock Resolve-AzureTenantId {
                if ($global:ToolkitTest.SimulatedTenantIds.ContainsKey([string] $Tenant)) {
                    return $global:ToolkitTest.SimulatedTenantIds[[string] $Tenant]
                }

                return ''
            }
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-m2'; governingTenantId = $script:MasterId; governedTenantId = $member002Id; governedTenantName = 'Member002'; status = 'active'; policySnapshot = $script:SnapshotBnk }
                [pscustomobject]@{ id = 'rel-m1-bnk'; governingTenantId = $script:MasterId; governedTenantId = $member001Id; governedTenantName = 'Member001'; status = 'active'; policySnapshot = $script:SnapshotBnk }
                [pscustomobject]@{ id = 'rel-m1-orphan'; governingTenantId = $script:MasterId; governedTenantId = $member001Id; governedTenantName = 'Member001'; status = 'active'; policySnapshot = [pscustomobject]@{ policyId = 'tpl-deleted'; version = '1' } }
            )
            $script:RelationshipParameters.ConfigurationPath = $copyFolder
            $script:RelationshipParameters.RelationshipStatus = 'All'
            $result = & $script:InvokeRelationshipScript -Parameter $script:RelationshipParameters
            $member001 = @($result.Output | Where-Object GovernedTenantId -eq $member001Id)

            $result.Output.Count | Should -Be 3
            $member001.Count | Should -Be 2
            @($member001 | Where-Object { $_.MemberConfigurationState -eq 'Nicht konfiguriert' }).Count | Should -Be 2
            @($member001 | Where-Object { $_.PolicyTemplateDisplayName -eq 'Bnk-Tier1-01' }).Count | Should -Be 1
            @($member001 | Where-Object { -not $_.TemplateExists }).Count | Should -Be 1
            $result.Lines | Should -Contain "[1] Member001 | $member001Id"
        }
    }

    Context 'Shared inventory reads' {
        It 'uses one relationship read and one template read at <_> configured Members' -ForEach @(7, 100, 700) {
            $memberCount = $_
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath "members-$memberCount.json"
            $members = @(
                for ($index = 1; $index -le $memberCount; $index++) {
                    @{ tenantPrimaryDomain = "member$index.example.com"; tenantId = ('00000000-0000-0000-0000-{0:x12}' -f $index); memberName = "Member$index" }
                }
            )
            & $script:WriteGovernanceConfiguration -Path $configPath -Group @{ tenantGroupBank = $members }
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-1'; governingTenantId = $script:MasterId; governedTenantId = '00000000-0000-0000-0000-0000000000ff'; governedTenantName = 'External'; status = 'active'; policySnapshot = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' } }
            )
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $configPath
                InventoryContract   = $true
                RelationshipStatus  = 'Active'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            $result = & $script:InvokeRelationshipScript -Parameter $parameters

            $result.Output.Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*governanceRelationships*' }).Count | Should -Be 1
            @($global:ToolkitTest.GraphCalls | Where-Object { $_.Url -like '*governancePolicyTemplates*' }).Count | Should -Be 1
        }

        It 'resolves every FQDN without a configured tenantId at most once at 100 Members' {
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'blank-ids.json'
            $members = @(
                for ($index = 1; $index -le 100; $index++) {
                    @{ tenantPrimaryDomain = "member$index.example.com"; tenantId = ''; memberName = "Member$index" }
                }
            )
            & $script:WriteGovernanceConfiguration -Path $configPath -Group @{ tenantGroupBank = $members }
            Mock Resolve-AzureTenantId {
                if ($Tenant -eq 'master.example.com') { return $global:ToolkitTest.MasterId }

                return ('00000000-0000-0000-0000-{0:x12}' -f [int] ($Tenant -replace '\D', ''))
            }
            $global:ToolkitTest.CustomRelationships = @(
                [pscustomobject]@{ id = 'rel-1'; governingTenantId = $script:MasterId; governedTenantId = '00000000-0000-0000-0000-000000000005'; governedTenantName = 'Member5'; status = 'active'; policySnapshot = [pscustomobject]@{ policyId = 'tpl-bnk-01'; version = '2' } }
            )
            $parameters = @{
                GoverningTenantFqdn = 'master.example.com'
                ConfigurationPath   = $configPath
                InventoryContract   = $true
                RelationshipStatus  = 'Active'
                EngineModulePath    = $global:ToolkitTest.EngineFolder
            }
            $result = & $script:InvokeRelationshipScript -Parameter $parameters

            $result.Output.Count | Should -Be 1
            $result.Output[0].MemberConfigurationState | Should -BeExactly 'Konfiguriert'
            $result.Output[0].MemberName | Should -BeExactly 'Member5'
            Should -Invoke Resolve-AzureTenantId -Times 100 -Exactly -ParameterFilter { $Tenant -like 'member*' }
        }

        It 'stops a repeating relationship nextLink with a loop guard and keeps the data read so far' {
            Mock Invoke-Graph {
                if ($Uri -eq $script:RelationshipsEndpoint) {
                    return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'rel-1'; governingTenantId = $script:MasterId; governedTenantId = $script:MemberId; status = 'active' }); '@odata.nextLink' = 'https://graph.microsoft.com/next' }
                }

                if ($Uri -eq 'https://graph.microsoft.com/next') {
                    return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'rel-1'; governingTenantId = $script:MasterId; governedTenantId = $script:MemberId; status = 'active' }); '@odata.nextLink' = 'https://graph.microsoft.com/next' }
                }

                return [pscustomobject]@{ value = @() }
            }
            $inventoryParameters = @{
                MasterSession       = [pscustomobject]@{ TenantId = $script:MasterId }
                ConfigurationPath   = $global:ToolkitTest.ConfigFile
                GoverningTenantFqdn = 'master.example.com'
                PrefetchedTemplate  = @(
                    [pscustomobject]@{ id = 'default'; displayName = 'Default'; version = '1' }
                )
            }
            $inventory = New-GovernanceMasterInventory @inventoryParameters

            $inventory.RelationshipInventoryComplete | Should -BeFalse
            $inventory.RelationshipInventoryIssue | Should -Match 'nextLink'
            $inventory.Relationships.Count | Should -Be 1
            $inventory.RelationshipById.ContainsKey('REL-1') | Should -BeTrue
        }

        It 'stops a repeating template nextLink and marks the template inventory incomplete' {
            Mock Invoke-Graph {
                if ($Uri -eq $script:PolicyTemplatesEndpoint) {
                    return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'tpl-1'; displayName = 'Bnk-Tier0-01' }); '@odata.nextLink' = 'https://graph.microsoft.com/next-templates' }
                }

                return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'tpl-2'; displayName = 'Bnk-Tier0-02' }); '@odata.nextLink' = 'https://graph.microsoft.com/next-templates' }
            }
            $inventory = Get-GovernanceTemplateInventory

            $inventory.TemplateInventoryComplete | Should -BeFalse
            $inventory.TemplateInventoryIssue | Should -Match 'unvollständig'
            @($inventory.Templates).Count | Should -Be 2
        }

        It 'does not swallow a Graph failure while reading the shared inventory' {
            Mock Invoke-Graph { throw 'Graph nicht erreichbar' }
            $inventoryParameters = @{
                MasterSession       = [pscustomobject]@{ TenantId = $script:MasterId }
                GoverningTenantFqdn = 'master.example.com'
            }

            { New-GovernanceMasterInventory @inventoryParameters } | Should -Throw -ExpectedMessage '*Graph nicht erreichbar*'
        }
    }

    Context 'Strict configured-Member loader' {
        It 'marks <Name> as AmbiguousMemberConfiguration and never picks the first group' -ForEach @(
            @{
                Name     = 'a Member in two groups'
                Group    = @{
                    tenantGroupBank    = @(@{ tenantPrimaryDomain = 'amb.example.com'; tenantId = '00000000-0000-0000-0000-0000000000a1'; memberName = 'Amb' })
                    tenantGroupInhouse = @(@{ tenantPrimaryDomain = 'amb.example.com'; tenantId = '00000000-0000-0000-0000-0000000000a1'; memberName = 'Amb' })
                }
                Fqdn     = @('amb.example.com')
                ErrorLike = '*mehreren Tenant-Gruppen*'
            }
            @{
                Name     = 'conflicting tenantIds'
                Group    = @{
                    tenantGroupBank = @(
                        @{ tenantPrimaryDomain = 'amb.example.com'; tenantId = '00000000-0000-0000-0000-0000000000a1'; memberName = 'Amb' }
                        @{ tenantPrimaryDomain = 'amb.example.com'; tenantId = '00000000-0000-0000-0000-0000000000a2'; memberName = 'Amb' }
                    )
                }
                Fqdn     = @('amb.example.com')
                ErrorLike = '*widersprüchliche*'
            }
            @{
                Name     = 'one tenantId under two FQDNs'
                Group    = @{
                    tenantGroupBank = @(
                        @{ tenantPrimaryDomain = 'one.example.com'; tenantId = '00000000-0000-0000-0000-0000000000a1'; memberName = 'One' }
                        @{ tenantPrimaryDomain = 'two.example.com'; tenantId = '00000000-0000-0000-0000-0000000000A1'; memberName = 'Two' }
                    )
                }
                Fqdn     = @('one.example.com', 'two.example.com')
                ErrorLike = '*mehreren FQDNs zugeordnet*'
            }
        ) {
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'strict.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $Group
            $strict = Get-GovernanceStrictConfiguredMember -ConfigurationPath $configPath -GoverningTenantFqdn 'master.example.com'

            @($strict.AmbiguousMembers).Count | Should -Be $Fqdn.Count
            @($strict.AmbiguousMembers.MemberTenantFqdn) | Should -Be $Fqdn

            foreach ($member in $strict.Members) {
                $member.ConfigurationState | Should -BeExactly 'AmbiguousMemberConfiguration'
                $member.ConfigurationResolved | Should -BeFalse
                $member.Group | Should -BeNullOrEmpty
                $member.Prefix | Should -BeNullOrEmpty
                $member.ConfigurationError | Should -BeLike $ErrorLike
            }

            $strict.MemberByTenantId.Count | Should -Be 0
        }

        It 'keeps a clean Member configured, treats a GUID in another case as no conflict and preserves the configuration order' {
            $group = @{
                tenantGroupBank     = @(
                    @{ tenantPrimaryDomain = 'b.example.com'; tenantId = '00000000-0000-0000-0000-0000000000b1'; memberName = 'B' }
                    @{ tenantPrimaryDomain = 'b.example.com'; tenantId = '00000000-0000-0000-0000-0000000000B1'; memberName = 'B' }
                )
                tenantGroupResource = @(@{ tenantPrimaryDomain = 'a.example.com'; tenantId = '00000000-0000-0000-0000-0000000000a1'; memberName = 'A' })
            }
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'clean.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $group
            $strict = Get-GovernanceStrictConfiguredMember -ConfigurationPath $configPath -GoverningTenantFqdn 'master.example.com'

            @($strict.Members.MemberTenantFqdn) | Should -Be @('b.example.com', 'a.example.com')
            @($strict.Members.Order) | Should -Be @(1, 2)
            @($strict.Members.ConfigurationState) | Should -Be @('Configured', 'Configured')
            @($strict.Members.Group) | Should -Be @('tenantGroupBank', 'tenantGroupResource')
            $strict.MemberByTenantId.ContainsKey('00000000-0000-0000-0000-0000000000B1') | Should -BeTrue
            $strict.AmbiguousMembers.Count | Should -Be 0
        }

        It 'keeps the legacy first-group metadata for option 4 and only adds the strict facts' {
            $group = @{
                tenantGroupBank    = @(@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = '00000000-0000-0000-0000-0000000000cc'; memberName = 'Twice' })
                tenantGroupInhouse = @(@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = '00000000-0000-0000-0000-0000000000cc'; memberName = 'Twice' })
            }
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'legacy.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $group
            $metadata = @(Get-GovernanceConfiguredMemberMetadata -ConfigurationPath $configPath -GoverningTenantFqdn 'master.example.com')

            $metadata.Count | Should -Be 1
            $metadata[0].Group | Should -BeExactly 'tenantGroupBank'
            $metadata[0].Prefix | Should -BeExactly 'Bnk'
            $metadata[0].ConfigurationState | Should -BeExactly 'AmbiguousMemberConfiguration'
            @($metadata[0].Groups) | Should -Be @('tenantGroupBank', 'tenantGroupInhouse')
        }

        It 'keeps refusing an ambiguous Member in the maintenance metadata of options 5 and 6' {
            $group = @{
                tenantGroupBank    = @(@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = '00000000-0000-0000-0000-0000000000cc'; memberName = 'Twice' })
                tenantGroupInhouse = @(@{ tenantPrimaryDomain = 'twice.example.com'; tenantId = '00000000-0000-0000-0000-0000000000cc'; memberName = 'Twice' })
            }
            $configPath = Join-Path -Path $global:ToolkitTest.TempRoot -ChildPath 'maintenance.json'
            & $script:WriteGovernanceConfiguration -Path $configPath -Group $group
            $metadata = @(Get-GovernanceMaintenanceMemberMetadata -ConfigurationPath $configPath -GoverningTenantFqdn 'master.example.com')

            $metadata[0].ConfigurationResolved | Should -BeFalse
            $metadata[0].Group | Should -BeNullOrEmpty
            $metadata[0].ConfigurationError | Should -BeLike '*mehreren Tenant-Gruppen*'
        }
    }

    Context 'Tenant ID session cache' {
        It 'resolves an FQDN only once within one run' {
            $first = Resolve-GovernanceTenantId -Tenant 'member.example.com'
            $second = Resolve-GovernanceTenantId -Tenant 'MEMBER.example.com'

            $first | Should -BeExactly $script:MemberId
            $second | Should -BeExactly $script:MemberId
            Should -Invoke Resolve-AzureTenantId -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'member.example.com' }
        }

        It 'keeps a successful resolution for the whole toolkit session but retries a failure in the next run' {
            $global:GovernanceToolkitSessionContext = [pscustomobject]@{
                GoverningTenantFqdn = 'master.example.com'
                MasterSession       = [pscustomobject]@{ TenantFqdn = 'master.example.com' }
            }

            Resolve-GovernanceTenantId -Tenant 'member.example.com' | Should -BeExactly $script:MemberId
            Resolve-GovernanceTenantId -Tenant 'offline.example.com' | Should -BeNullOrEmpty
            Resolve-GovernanceTenantId -Tenant 'offline.example.com' | Should -BeNullOrEmpty
            Reset-GovernanceRunState
            Resolve-GovernanceTenantId -Tenant 'member.example.com' | Should -BeExactly $script:MemberId
            Resolve-GovernanceTenantId -Tenant 'offline.example.com' | Should -BeNullOrEmpty

            Should -Invoke Resolve-AzureTenantId -Times 1 -Exactly -ParameterFilter { $Tenant -eq 'member.example.com' }
            Should -Invoke Resolve-AzureTenantId -Times 2 -Exactly -ParameterFilter { $Tenant -eq 'offline.example.com' }
        }
    }
}

Describe 'Compact console presentation' {
    BeforeAll {
        # Ein Inventar mit drei konfigurierten und vier nicht konfigurierten Beziehungen, darunter auffällige Zustände.
        function New-CompactInventoryFixture {
            $member002Id = '0abf2c12-afae-4eec-928f-c24449740bc5'
            $member001Id = '71eb790d-02b5-42d7-9f96-56bce0ba5f49'
            $master = '3d2f8d8e-8f3a-4f56-8f0a-6b6a9d4a2c11'
            $member = [pscustomobject]@{
                Order                 = 1
                MemberName            = 'Member002'
                MemberTenantFqdn      = 'm365x61557987.onmicrosoft.com'
                TenantPrimaryDomain   = 'm365x61557987.onmicrosoft.com'
                TenantId              = $member002Id
                MemberTenantId        = $member002Id
                ConfigurationResolved = $true
            }
            $names = @{ 'tpl-t0' = 'Bnk-Tier0-01'; 'tpl-t1' = 'Bnk-Tier1-01'; 'tpl-t3' = 'Bnk-Tier3-01'; 'tpl-len' = 'Lennart-Handmade' }
            $entries = @{
                'tpl-t0'  = [pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' }
                'tpl-t1'  = [pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' }
                'tpl-t3'  = [pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' }
                'tpl-len' = [pscustomobject]@{ TemplateManagementState = 'UntrackedTemplate' }
            }
            $specifications = @(
                @{ Id = '1d7a603c-bdc0-42d2-95f3-a2961c930030'; Tenant = $member002Id; Name = 'Member002'; Policy = 'tpl-t0'; Version = 4; Configured = $true }
                @{ Id = '69332a88-0532-48bb-966d-a1b8fb53d29e'; Tenant = $member002Id; Name = 'Member002'; Policy = 'tpl-t1'; Version = 2; Configured = $true }
                @{ Id = '2a059bb4-31a5-4239-88c9-8776cf350e27'; Tenant = $member002Id; Name = 'Member002'; Policy = 'tpl-t3'; Version = 1; Configured = $true }
                @{ Id = 'c6235dc2-535f-42cf-8556-0f228039b721'; Tenant = $member001Id; Name = 'Member001'; Policy = 'tpl-t0'; Version = 4; Configured = $false }
                @{ Id = 'b79e3fdb-6048-46bc-bc68-bc3ab290195a'; Tenant = $member001Id; Name = 'Member001'; Policy = 'tpl-len'; Version = 2; Configured = $false }
                @{ Id = '2878b25b-9a02-472c-802c-b42ee564a3ac'; Tenant = $member001Id; Name = 'Member001'; Policy = 'a1df24b0-bd55-4bd4-875b-4c160de5bf56'; Version = 1; Configured = $false }
            )
            $items = @(
                foreach ($specification in $specifications) {
                    $raw = [pscustomobject]@{
                        id                 = $specification.Id
                        governingTenantId  = $master
                        governedTenantId   = $specification.Tenant
                        governedTenantName = $specification.Name
                        status             = 'active'
                        createdType        = 'approvedByAdmin'
                        creationDateTime   = '2026-11-27T11:24:00Z'
                        policySnapshot     = [pscustomobject]@{ policyId = $specification.Policy; version = $specification.Version }
                    }
                    $convertParameters = @{
                        Relationship        = $raw
                        Member              = if ($specification.Configured) { $member } else { $null }
                        TemplateDisplayName = $names
                        TemplateEntry       = $entries[$specification.Policy]
                    }
                    ConvertTo-GovernanceRelationshipInventoryObject @convertParameters
                }
            )

            return [pscustomobject]@{ Member = $member; Item = $items }
        }

        function Get-RenderedLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.TrimEnd() })
        }
    }

    BeforeEach {
        $script:ConsoleLastLineKind = 'Text'
        $script:ConsoleWidthOverride = 400
        $script:DiagnosticOutput = $false
    }

    AfterEach {
        $script:ConsoleWidthOverride = 400
        $script:DiagnosticOutput = $false
    }

    Context 'central blank-line policy' {
        It 'never prints two consecutive blank lines or a blank line directly below a heading underline' {
            $captured = & {
                Write-Log -Message 'Text'
                Write-Log -Message ''
                Write-Log -Message ''
                Write-Log -Message 'ÜBERSCHRIFT'
                Write-Log -Message '-----------'
                Write-Log -Message ''
                Write-Log -Message 'Inhalt'
                Write-Log -Message ''
                Write-Log -Message 'Weiterer Inhalt'
            } *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })

            $lines | Should -Be @('Text', '', 'ÜBERSCHRIFT', '-----------', 'Inhalt', '', 'Weiterer Inhalt')
        }

        It 'keeps every line including blank ones in the log file' {
            $logFile = Join-Path -Path $TestDrive -ChildPath 'compact.log'
            $previousLogPath = $script:LogFilePath
            $script:LogFilePath = $logFile

            try {
                $null = & {
                    Write-Log -Message 'Text'
                    Write-Log -Message ''
                    Write-Log -Message ''
                    Write-Log -Message 'ÜBERSCHRIFT'
                    Write-Log -Message '-----------'
                    Write-Log -Message ''
                } *>&1
            }
            finally {
                $script:LogFilePath = $previousLogPath
            }

            @(Get-Content -LiteralPath $logFile -Encoding UTF8).Count | Should -Be 6
        }
    }

    Context 'counter packing and wrapping' {
        It 'packs counters to at most three per line below 100 columns and four from 100 columns: <Width>' -ForEach @(
            @{ Width = 80; Expected = 3 }
            @{ Width = 100; Expected = 4 }
            @{ Width = 120; Expected = 4 }
        ) {
            $script:ConsoleWidthOverride = $Width
            $items = @('Current: 3', 'Missing: 0', 'Stale: 0', 'PendingRequest: 0', 'Orphan: 1', 'Empty: 0', 'OtherGroup: 1')

            $packed = @(Format-GovernanceCounterLine -Item $items)

            @($packed | ForEach-Object { @($_ -split ' \| ').Count } | Measure-Object -Maximum).Maximum | Should -Be $Expected
            (@($packed | ForEach-Object { $_ -split ' \| ' }) -join ';') | Should -BeExactly ($items -join ';')
            @($packed | Where-Object { $_.Length -gt ($Width - 6) }).Count | Should -Be 0
            $packed.Count | Should -BeLessThan $items.Count
        }

        It 'wraps long text at word boundaries and never splits GUIDs, FQDNs or request IDs' {
            $guid = '1d7a603c-bdc0-42d2-95f3-a2961c930030'
            $fqdn = 'sehr-langer-hostname.m365x61557987.onmicrosoft.com'
            $text = "Grund: Request $guid für $fqdn wurde nicht gefunden und muss manuell geprüft werden | Template-ID: $guid"

            $wrapped = @(Split-ConsoleText -Text $text -Width 40 -ContinuationIndent 4)

            $wrapped.Count | Should -BeGreaterThan 2
            ($wrapped -join ' ') | Should -Match ([regex]::Escape($guid))
            ($wrapped -join ' ') | Should -Match ([regex]::Escape($fqdn))
            @($wrapped | Where-Object { $_ -like '*| ' -or $_ -match '^\s*\|' }).Count | Should -Be 0
            @($wrapped | Select-Object -Skip 1 | Where-Object { $_ -notmatch '^ {4}\S' }).Count | Should -Be 0
            (($wrapped -join ' ') -replace '\s+', ' ') | Should -BeExactly (($text -replace '\s+', ' '))
        }

        It 'wraps on the console only and writes the complete line to the log file' {
            $logFile = Join-Path -Path $TestDrive -ChildPath 'wrap.log'
            $previousLogPath = $script:LogFilePath
            $script:LogFilePath = $logFile
            $script:ConsoleWidthOverride = 60
            $guid = '1d7a603c-bdc0-42d2-95f3-a2961c930030'
            $message = "Beziehung $guid wurde im Master-Inventar nicht gefunden und wird nicht verändert."

            try {
                $captured = & { Write-Log -Wrap -Message $message } *>&1
            }
            finally {
                $script:LogFilePath = $previousLogPath
            }

            $console = @(Get-RenderedLine -Output $captured)
            $logged = @(Get-Content -LiteralPath $logFile -Encoding UTF8)

            $console.Count | Should -BeGreaterThan 1
            @($console | Where-Object { $_.Length -gt 60 }).Count | Should -Be 0
            ($console -join ' ') | Should -Match ([regex]::Escape($guid))
            $logged.Count | Should -Be 1
            $logged[0] | Should -BeLike "*$message"
        }
    }

    Context 'option 3 inventory layout' {
        It 'prints the Member identity once and every relationship ID completely: <Width> columns' -ForEach @(
            @{ Width = 80 }
            @{ Width = 100 }
            @{ Width = 120 }
        ) {
            $script:ConsoleWidthOverride = $Width
            $fixture = New-CompactInventoryFixture

            $captured = Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship $fixture.Item *>&1
            $lines = @(Get-RenderedLine -Output $captured)
            $trimmed = @($lines | ForEach-Object { $_.Trim() })
            $joined = $trimmed -join "`n"

            @($trimmed | Where-Object { $_ -like '*m365x61557987.onmicrosoft.com*' }).Count | Should -Be 1
            @($trimmed | Where-Object { $_ -like '*0abf2c12-afae-4eec-928f-c24449740bc5*' }).Count | Should -Be 1
            $trimmed | Should -Contain '[1] Member002 | m365x61557987.onmicrosoft.com'
            $trimmed | Should -Contain 'Status: Konfiguriert | Aktive Beziehungen: 3'
            $trimmed | Should -Contain 'NICHT KONFIGURIERTE TENANTS'
            $trimmed | Should -Contain '[1] Member001 | 71eb790d-02b5-42d7-9f96-56bce0ba5f49'

            foreach ($item in $fixture.Item) {
                @($trimmed | Where-Object { $_ -eq "ID: $($item.RelationshipId)" }).Count |
                    Should -Be 1 -Because $item.RelationshipId
            }

            @($trimmed | Where-Object { $_ -match '^\[\d+\.\d+\] ' }).Count | Should -Be 6
            @($trimmed | Where-Object { $_ -like 'Member:*' -or $_ -like 'FQDN:*' -or $_ -like 'Konfiguration:*' -or $_ -like 'TenantName:*' }).Count |
                Should -Be 0
            $joined | Should -Not -Match 'GovernedTenantId|Governed-Tenant-ID|CreatedType|Systembeziehung|Governing-Tenant-ID'
            @($lines | Where-Object { $_.Length -gt $Width }).Count | Should -Be 0
            @($trimmed | Where-Object { $_ -eq '' }).Count | Should -BeLessOrEqual 5
        }

        It 'keeps the printed rows equal to the counters and shows unconfigured tenants with their tenant ID only' {
            $fixture = New-CompactInventoryFixture

            $captured = Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship $fixture.Item *>&1
            $trimmed = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })

            $trimmed | Should -Contain 'Umfang: Alle Beziehungen im Master | Filter: Aktiv'
            $trimmed | Should -Contain 'Beziehungen: 6 | Konfiguriert: 3 | Nicht konfiguriert: 3'
            $trimmed | Should -Contain 'Tenants: 1 | Beziehungen: 3'
            @($trimmed | Where-Object { $_ -match '^\[\d+\.\d+\] ' }).Count | Should -Be 6
            $trimmed | Should -Contain 'Tenant-ID: 0abf2c12-afae-4eec-928f-c24449740bc5'
            @($trimmed | Where-Object { $_ -like '*onmicrosoft.com*' -and $_ -like '*Member001*' }).Count | Should -Be 0
        }

        It 'shows the reason and the stable IDs for unusual relationship states without -Diagnostic' {
            $fixture = New-CompactInventoryFixture

            $captured = Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship $fixture.Item *>&1
            $trimmed = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })

            @($trimmed | Where-Object { $_ -like '*| Untracked' }).Count | Should -Be 1
            @($trimmed | Where-Object { $_ -like 'Grund: Template außerhalb der Namenskonvention*Template-ID: tpl-len' }).Count | Should -Be 1
            @($trimmed | Where-Object { $_ -like '*| Nicht im Inventar' }).Count | Should -Be 1
            @($trimmed | Where-Object { $_ -like 'Grund: Template nicht im Master-Template-Inventar*Template-ID: a1df24b0-bd55-4bd4-875b-4c160de5bf56' }).Count |
                Should -Be 1
            @($trimmed | Where-Object { $_ -like 'Grund:*' }).Count | Should -Be 2
        }

        It 'reports an incomplete template inventory as not reliable instead of a missing template' {
            $fixture = New-CompactInventoryFixture
            $inventoryState = [pscustomobject]@{
                TemplateInventoryComplete     = $false
                TemplateInventoryIssue        = 'Seite 2 fehlt.'
                RelationshipInventoryComplete = $true
                RelationshipInventoryIssue    = ''
            }

            $captured = Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship $fixture.Item -Inventory $inventoryState *>&1
            $trimmed = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })

            @($trimmed | Where-Object { $_ -like '*DIAGNOSE' }).Count | Should -Be 1
            @($trimmed | Where-Object { $_ -match '^\[WARN\]$' }).Count | Should -Be 0
            @($trimmed | Where-Object { $_ -like 'Grund: Template nicht im unvollständig gelesenen Template-Inventar*nicht belastbar*' }).Count |
                Should -Be 1
        }

        It 'keeps business inventory details off the console even with -Diagnostic and never changes the structured inventory objects' {
            $fixture = New-CompactInventoryFixture
            $before = $fixture.Item | ConvertTo-Json -Depth 8
            $script:DiagnosticOutput = $false
            $normal = @(Get-RenderedLine -Output (Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship $fixture.Item *>&1))
            $script:DiagnosticOutput = $true
            $script:ConsoleLastLineKind = 'Text'
            $diagnostic = @(Get-RenderedLine -Output (Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship $fixture.Item *>&1))
            $after = $fixture.Item | ConvertTo-Json -Depth 8

            $after | Should -BeExactly $before
            # -Diagnostic ist eine technische Ausführungsspur und erweitert keine fachlichen Inventare.
            $diagnostic.Count | Should -Be $normal.Count
            @($normal | Where-Object { $_ -like '*Governed-Tenant-ID:*' -or $_ -like '*Graph:*' -or $_ -like '*CreatedType:*' }).Count | Should -Be 0
            @($diagnostic | Where-Object { $_ -like '*Governed-Tenant-ID:*' -or $_ -like '*Graph:*' -or $_ -like '*CreatedType:*' }).Count | Should -Be 0
            @($normal | Where-Object { $_ -match '^\s*\[\d+\.\d+\] ' }).Count | Should -Be 6
            @($diagnostic | Where-Object { $_ -match '^\s*\[\d+\.\d+\] ' }).Count | Should -Be 6
        }

        It 'needs at most two lines per relationship in the normal view' {
            $fixture = New-CompactInventoryFixture
            $script:ConsoleWidthOverride = 120

            $captured = Write-GovernanceRelationshipInventory -Member @($fixture.Member) -Relationship @($fixture.Item | Where-Object { $_.MemberConfigurationState -eq 'Konfiguriert' }) *>&1
            $lines = @(Get-RenderedLine -Output $captured)

            # Kopf (4) + Member (3) + Leerzeilen (3) + 3 Beziehungen mit je zwei Zeilen.
            $lines.Count | Should -BeLessOrEqual 16
        }
    }

    Context 'planned screen, completion block and main menu' {
        It 'keeps option 7 planned, free of Graph calls and readable at 80 columns' {
            Mock Invoke-GovernanceToolkitScript {}
            Mock Connect-GovernanceTenant {}
            Mock Invoke-Graph {}
            $script:ConsoleWidthOverride = 80
            $operation = Get-GovernanceToolkitMenuOperation -Number '7'
            $ui = New-FakeHostUi -Answers @('H')

            $captured = @(Show-GovernancePlannedOperation -Operation $operation -HostUi $ui *>&1)
            $lines = @(Get-RenderedLine -Output $captured)
            $trimmed = @($lines | ForEach-Object { $_.Trim() })

            $operation.Availability | Should -BeExactly 'Planned'
            $trimmed | Should -Contain 'FUNKTION IN VORBEREITUNG'
            $trimmed | Should -Contain 'Funktion: Remove-GovernanceRelationship'
            $trimmed | Should -Contain 'Es wurden keine Änderungen in Microsoft Entra vorgenommen.'
            $trimmed | Should -Contain '[H] Hauptmenü'
            @($lines | Where-Object { $_.Length -gt 80 }).Count | Should -Be 0
            Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
            Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'packs the completion block into scope, counter and prompt lines: <Width> columns' -ForEach @(
            @{ Width = 80 }
            @{ Width = 100 }
            @{ Width = 120 }
        ) {
            $script:ConsoleWidthOverride = $Width
            $summary = @(
                [pscustomobject]@{ Label = 'Umfang'; Value = 'Alle Beziehungen im Master' }
                [pscustomobject]@{ Label = 'Filter'; Value = 'Aktiv' }
                [pscustomobject]@{ Label = 'Beziehungen'; Count = 6 }
                [pscustomobject]@{ Label = 'Member mit Beziehungen'; Count = 1 }
                [pscustomobject]@{ Label = 'Nicht konfigurierte Tenants'; Count = 1 }
            )
            $ui = New-FakeHostUi -Answers @('H')

            $captured = @(Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen anzeigen' -Summary $summary -HostUi $ui *>&1)
            $lines = @(Get-RenderedLine -Output $captured)
            $trimmed = @($lines | ForEach-Object { $_.Trim() })

            $trimmed | Should -Contain 'AUSGABE ABGESCHLOSSEN'
            $trimmed | Should -Contain 'Vorgang: Governance-Beziehungen anzeigen'
            $trimmed | Should -Contain 'Umfang: Alle Beziehungen im Master | Filter: Aktiv'
            @($trimmed | Where-Object { $_ -like 'Beziehungen: 6*' }).Count | Should -Be 1
            (Get-CounterItem $trimmed) | Should -Contain 'Member mit Beziehungen: 1'
            (Get-CounterItem $trimmed) | Should -Contain 'Nicht konfigurierte Tenants: 1'
            $trimmed | Should -Contain '[H] Hauptmenü'
            $trimmed | Should -Contain 'HAUPTMENÜ'
            @($lines | Where-Object { $_.Length -gt $Width }).Count | Should -Be 0
            $ui.ReadCount | Should -Be 1
        }

        It 'renders header, menu and help within 80 columns without truncating the Member FQDN or account' {
            $script:ConsoleWidthOverride = 80
            $longSession = [pscustomobject]@{
                Account            = 'admin@master.example.com'
                RoleName           = 'Tenant Governance Administrator'
                RoleDefinitionId   = '00000000-0000-0000-0000-0000000000d1'
                RoleAssignmentType = 'Activated'
                RoleStartUtc       = [DateTime]::UtcNow.AddMinutes(-5)
                RoleEndUtc         = [DateTime]::UtcNow.AddHours(1)
                RoleAssignments    = @()
            }
            $longContext = [pscustomobject]@{
                GoverningTenantFqdn = 'sehr-langer-master-tenant-name.onmicrosoft.com'
                MasterSession       = $longSession
                ConfiguredMembers   = @('a', 'b')
            }

            $captured = & {
                Write-GovernanceToolkitHeader -SessionContext $longContext -PowerShellVersion '7.6.10'
                Show-GovernanceToolkitMenu
                Show-GovernanceToolkitHelp
            } *>&1
            $lines = @(Get-RenderedLine -Output $captured)
            $joined = ($lines | ForEach-Object { $_.Trim() }) -join "`n"

            $joined | Should -Match 'sehr-langer-master-tenant-name\.onmicrosoft\.com'
            $joined | Should -Match 'admin@master\.example\.com'
            @($lines | Where-Object { $_.Length -gt 80 }).Count | Should -Be 0
        }
    }

    Context 'counters of options 4, 5 and 6' {
        It 'keeps every counter of the option 4 comparison and packs them into short lines' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName       = 'Member002'
                    MemberTenantFqdn = 'm365x61557987.onmicrosoft.com'
                    MemberTenantId   = '0abf2c12-afae-4eec-928f-c24449740bc5'
                    AssessmentState  = 'Maintenance'
                    Counts           = [pscustomobject]@{
                        Current = 3; Missing = 1; Stale = 1; PendingRequest = 0; Orphan = 1; Empty = 0; OtherGroup = 1
                        DuplicateRelationships = 0; DuplicateRequests = 0; UnknownRequest = 0; DataUnavailable = 0
                    }
                    Assessments      = @()
                }
            )

            $captured = Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured)
            $counters = Get-CounterItem ($lines | ForEach-Object { $_.Trim() })

            # Der kompakte Vergleichsbericht zeigt die Pflichtzähler und nur die tatsächlich vorhandenen Befunde.
            foreach ($expected in @('Current: 3', 'Missing: 1', 'Stale: 1', 'Orphan: 1', 'OtherGroup: 1')) {
                $counters | Should -Contain $expected
            }

            foreach ($suppressed in @('PendingRequest: 0', 'Empty: 0', 'Verarbeitete Member: 1', 'Doppelte Beziehungen: 0', 'Daten nicht verfügbar: 0')) {
                $counters | Should -Not -Contain $suppressed
            }

            @($lines | Where-Object { $_.Length -gt 80 }).Count | Should -Be 0
            @($lines | Where-Object { $_ -match '^\s*(Current|Missing|Stale|Orphan):\s+\d+\s*$' }).Count | Should -Be 0
        }

        It 'renders a concise no-action result for a completely current Member' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{ State = 'Current'; InitialRelationshipState = 'Current' }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })
            $counters = @(Get-CounterItem $lines)

            $lines | Should -Contain 'AKTUALISIERUNGSERGEBNIS'
            $counters | Should -Contain 'Member geprüft: 1'
            $counters | Should -Contain 'Aktualisierungen erforderlich: 0'
            $lines | Should -Contain 'Keine Änderungen erforderlich.'
            @($lines | Where-Object { $_ -like '*Verarbeitete Member*' }).Count | Should -Be 0
            @($lines | Where-Object { $_ -like '*Requests gefunden*' }).Count | Should -Be 0
            @($lines | Where-Object { $_ -like '*Beziehungen verifiziert*' }).Count | Should -Be 0
            @($lines | Where-Object { $_ -like '*MEMBER-ÜBERSICHT*' }).Count | Should -Be 0
            @($lines | Where-Object { $_ -like '*NÄCHSTE SCHRITTE*' }).Count | Should -Be 0
        }

        It 'never hides blocked items behind the concise no-action result' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Blocked'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 1
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'Blocked'
                            InitialRelationshipState = 'Missing'
                            MemberName               = 'Member 1'
                            MemberTenantFqdn         = 'member1.example.com'
                            TemplateDisplayName      = 'Bnk-Tier0-01'
                            Reason                   = 'Keine gültige Option-[4]-Bewertung'
                        }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })
            $counters = @(Get-CounterItem $lines)

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            $counters | Should -Contain 'Blockierte Elemente: 1'
            $lines | Should -Contain 'BLOCKIERTE ELEMENTE'
            @($lines | Where-Object { $_ -match 'Grund:\s+Keine gültige Option-\[4\]-Bewertung' }).Count | Should -Be 1
            $lines | Should -Contain 'NÄCHSTE SCHRITTE'
        }

        It 'never hides pending requests behind the concise no-action result' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'PendingApproval'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 1
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'Missing_PendingRequest'
                            InitialRelationshipState = 'Missing'
                            InitialRequestState      = 'pending'
                        }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })
            $counters = @(Get-CounterItem $lines)

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            $counters | Should -Contain 'Weiterhin ausstehend: 1'
            $lines | Should -Contain 'NÄCHSTE SCHRITTE'
            @($lines | Where-Object { $_ -match 'Option \[5\] erneut ausführen' }).Count | Should -Be 1
        }

        It 'keeps the complete reporting for mixed Member results' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{ State = 'Current'; InitialRelationshipState = 'Current' }
                    )
                }
                [pscustomobject]@{
                    MemberName            = 'Member 2'
                    MemberTenantFqdn      = 'member2.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b3'
                    Status                = 'Updated'
                    UpdatesRequired       = 1
                    RequestsStillPending  = 0
                    RelationshipsVerified = 1
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'Accepted_Verified'
                            InitialRelationshipState = 'Missing'
                            TransitionType           = 'CreatedNewRelationship'
                        }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })
            $counters = @(Get-CounterItem $lines)

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            $counters | Should -Contain 'Verarbeitete Member: 2'
            $counters | Should -Contain 'Aktualisiert: 1'
            $counters | Should -Contain 'Bereits aktuell: 1'
            $lines | Should -Contain 'MEMBER-ÜBERSICHT'
            $lines | Should -Contain 'BEZIEHUNGSÜBERGANG'
        }

        It 'keeps the failure diagnostics for a failed assessment' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Failed'
                    AssessmentState       = 'Failed'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = 'Die Option-[4]-Bewertung ist fehlgeschlagen.'
                    Items                 = @()
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })
            $counters = @(Get-CounterItem $lines)

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            $counters | Should -Contain 'Fehlgeschlagen: 1'
            @($lines | Where-Object { $_ -match 'Fehler:\s+Die Option-\[4\]-Bewertung ist fehlgeschlagen' }).Count | Should -Be 1
        }

        It 'keeps the OtherGroup exclusion information visible' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 1
                    IgnoredOtherGroup     = 1
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'Excluded'
                            InitialRelationshipState = 'OtherGroup'
                        }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })
            $counters = @(Get-CounterItem $lines)

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            $counters | Should -Contain 'Ausgeschlossene Elemente: 1'
            @($lines | Where-Object { $_ -like '*OtherGroup*' }).Count | Should -BeGreaterThan 0
        }

        It 'keeps the cleanup hint for an Orphan-only Member visible' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'CleanupOnly'
                            InitialRelationshipState = 'Orphan'
                        }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            @($lines | Where-Object { $_ -match 'Option \[6\]' }).Count | Should -BeGreaterThan 0
        }

        It 'keeps the onboarding hint for an OnboardingOnly Member visible' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'OnboardingOnly'
                            InitialRelationshipState = 'Missing'
                        }
                    )
                }
            )

            $captured = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1
            $lines = @(Get-RenderedLine -Output $captured | ForEach-Object { $_.Trim() })

            $lines | Should -Not -Contain 'Keine Änderungen erforderlich.'
            @($lines | Where-Object { $_ -match 'Option \[1\]' }).Count | Should -BeGreaterThan 0
        }

        It 'keeps the structured update result objects unchanged after the concise rendering' {
            $script:ConsoleWidthOverride = 80
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{ State = 'Current'; InitialRelationshipState = 'Current' }
                    )
                }
            )
            $before = $results | ConvertTo-Json -Depth 10 -Compress

            $null = Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1

            ($results | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        }
    }
}

Describe 'Technical execution diagnostics (-Diagnostic)' {
    BeforeAll {
        function Get-DiagnosticLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }
    }

    BeforeEach {
        $script:ConsoleLastLineKind = 'Text'
        $script:ConsoleWidthOverride = 400
        $script:DiagnosticOutput = $false
    }

    AfterEach {
        $script:ConsoleWidthOverride = 400
        $script:DiagnosticOutput = $false
    }

    Context 'Write-Log separation of technical and operational details' {
        It 'suppresses technical detail lines without -Diagnostic and shows them with -Diagnostic' {
            $script:DiagnosticOutput = $false
            $normal = @(Get-DiagnosticLine -Output (Write-Log -Detail -Message 'technische Zeile' *>&1))
            $script:ConsoleLastLineKind = 'Text'
            $script:DiagnosticOutput = $true
            $diagnostic = @(Get-DiagnosticLine -Output (Write-Log -Detail -Message 'technische Zeile' *>&1))

            @($normal | Where-Object { $_ -like '*technische Zeile*' }).Count | Should -Be 0
            @($diagnostic | Where-Object { $_ -like '*technische Zeile*' }).Count | Should -Be 1
        }

        It 'never shows operational detail lines on the console, with or without -Diagnostic' {
            $script:DiagnosticOutput = $false
            $normal = @(Get-DiagnosticLine -Output (Write-Log -OperationalDetail -Message 'fachliche Zeile' *>&1))
            $script:ConsoleLastLineKind = 'Text'
            $script:DiagnosticOutput = $true
            $diagnostic = @(Get-DiagnosticLine -Output (Write-Log -OperationalDetail -Message 'fachliche Zeile' *>&1))

            @($normal | Where-Object { $_ -like '*fachliche Zeile*' }).Count | Should -Be 0
            @($diagnostic | Where-Object { $_ -like '*fachliche Zeile*' }).Count | Should -Be 0
        }

        It 'writes both detail kinds to the log file regardless of -Diagnostic' {
            $logPath = Join-Path -Path $TestDrive -ChildPath 'diagnostic.log'
            Initialize-LogFile -RequestedPath $logPath

            try {
                $script:DiagnosticOutput = $false
                $null = Write-Log -Detail -Message 'technisch im Log' *>&1
                $null = Write-Log -OperationalDetail -Message 'fachlich im Log' *>&1
                $content = [System.IO.File]::ReadAllText($logPath)
            }
            finally {
                $script:LogFilePath = $null
            }

            $content | Should -Match 'technisch im Log'
            $content | Should -Match 'fachlich im Log'
        }
    }

    Context 'Write-GovernanceTrace prefixes' {
        It 'prefixes technical lines with the requested category' {
            $script:DiagnosticOutput = $true
            $captured = @(
                Write-GovernanceTrace -Category AUTH -Message 'Tenant: master.example.com' *>&1
                Write-GovernanceTrace -Category TOKEN -Message 'Tenant-ID geprüft' *>&1
                Write-GovernanceTrace -Category PIM -Message 'Rolle bereits aktiv' *>&1
                Write-GovernanceTrace -Category GRAPH -Message 'GET /v1.0/directory/tenantGovernance/governancePolicyTemplates' *>&1
                Write-GovernanceTrace -Category PHASE -Message 'Template-Inventar abgeschlossen: 7 Einträge' *>&1
                Write-GovernanceTrace -Category VERIFY -Message 'Beziehung verifiziert' *>&1
                Write-GovernanceTrace -Category ERROR -Message 'HTTP 403' *>&1
            )
            $lines = @(Get-DiagnosticLine -Output $captured)

            $lines | Should -Contain '[AUTH] Tenant: master.example.com'
            $lines | Should -Contain '[TOKEN] Tenant-ID geprüft'
            $lines | Should -Contain '[PIM] Rolle bereits aktiv'
            $lines | Should -Contain '[GRAPH] GET /v1.0/directory/tenantGovernance/governancePolicyTemplates'
            $lines | Should -Contain '[PHASE] Template-Inventar abgeschlossen: 7 Einträge'
            $lines | Should -Contain '[VERIFY] Beziehung verifiziert'
            $lines | Should -Contain '[ERROR] HTTP 403'
        }

        It 'suppresses trace lines without -Diagnostic' {
            $script:DiagnosticOutput = $false
            $captured = @(Write-GovernanceTrace -Category AUTH -Message 'Tenant: master.example.com' *>&1)
            $lines = @(Get-DiagnosticLine -Output $captured)

            @($lines | Where-Object { $_ -match '\[AUTH\]' }).Count | Should -Be 0
        }

        It 'rejects an unknown trace category' {
            { Write-GovernanceTrace -Category UNKNOWN -Message 'x' } | Should -Throw
        }
    }

    Context 'token validation tracing' {
        It 'shows tenant, account and scope validation only with -Diagnostic' {
            $claims = [pscustomobject]@{
                TenantId    = '00000000-0000-0000-0000-0000000000a1'
                Account     = 'admin@master.example.com'
                IsDelegated = $true
                Scopes      = @('Directory.Read.All', 'Policy.Read.All')
                ObjectId    = '00000000-0000-0000-0000-0000000000c1'
                Wids        = @()
            }
            $identityParameters = @{
                Claims           = $claims
                ExpectedTenantId = '00000000-0000-0000-0000-0000000000a1'
                TenantFqdn       = 'master.example.com'
                RequiredScopes   = @('Directory.Read.All', 'Policy.Read.All')
            }

            $script:DiagnosticOutput = $false
            $normal = @(Get-DiagnosticLine -Output (Assert-TokenIdentity @identityParameters *>&1))
            $script:ConsoleLastLineKind = 'Text'
            $script:DiagnosticOutput = $true
            $diagnostic = @(Get-DiagnosticLine -Output (Assert-TokenIdentity @identityParameters *>&1))

            @($normal | Where-Object { $_ -match '\[TOKEN\]' }).Count | Should -Be 0
            @($diagnostic | Where-Object { $_ -match '\[TOKEN\] Tenant-ID geprüft' }).Count | Should -Be 1
            @($diagnostic | Where-Object { $_ -match '\[TOKEN\] Erforderliche Scopes vorhanden: 2/2' }).Count | Should -Be 1
        }

        It 'keeps the token identity failure blocking and unchanged' {
            $claims = [pscustomobject]@{
                TenantId    = '00000000-0000-0000-0000-0000000000ff'
                Account     = 'admin@other.example.com'
                IsDelegated = $true
                Scopes      = @('Directory.Read.All')
                ObjectId    = '00000000-0000-0000-0000-0000000000c1'
                Wids        = @()
            }
            $identityParameters = @{
                Claims           = $claims
                ExpectedTenantId = '00000000-0000-0000-0000-0000000000a1'
                TenantFqdn       = 'master.example.com'
                RequiredScopes   = @('Directory.Read.All')
            }

            { Assert-TokenIdentity @identityParameters } | Should -Throw '*erwartet wird*'
        }
    }

    Context 'Graph request tracing' {
        It 'shows method, API version, path, status and correlation IDs only with -Diagnostic' {
            $script:DiagnosticOutput = $true
            $script:ActiveSession = [pscustomobject]@{
                Engine    = [pscustomobject]@{}
                TenantId  = '00000000-0000-0000-0000-0000000000a1'
                TenantFqdn = 'master.example.com'
            }
            $script:GovernanceEngineModule = $null

            Mock Invoke-AzureApiRequest {
                [pscustomobject]@{
                    Success    = $true
                    StatusCode = 200
                    Body       = [pscustomobject]@{ value = @() }
                    Headers    = @{
                        'request-id'        = 'req-1234'
                        'client-request-id' = 'client-5678'
                    }
                }
            }

            try {
                $captured = @(Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates' *>&1)
            }
            finally {
                $script:ActiveSession = $null
            }

            $lines = @(Get-DiagnosticLine -Output $captured)

            @($lines | Where-Object { $_ -match '\[GRAPH\] GET v1\.0 /v1\.0/directory/tenantGovernance/governancePolicyTemplates' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -match '\[GRAPH\] HTTP 200.*request-id: req-1234' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -match 'client-request-id: client-5678' }).Count | Should -Be 1
        }

        It 'suppresses the Graph trace without -Diagnostic and issues no additional request' {
            $script:DiagnosticOutput = $false
            $script:ActiveSession = [pscustomobject]@{
                Engine    = [pscustomobject]@{}
                TenantId  = '00000000-0000-0000-0000-0000000000a1'
                TenantFqdn = 'master.example.com'
            }
            $script:GovernanceEngineModule = $null
            $script:GraphCallCount = 0

            Mock Invoke-AzureApiRequest {
                $script:GraphCallCount++
                [pscustomobject]@{ Success = $true; StatusCode = 200; Body = [pscustomobject]@{ value = @() }; Headers = @{} }
            }

            try {
                $captured = @(Invoke-MgGraphRequest -Method GET -Uri 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governancePolicyTemplates' *>&1)
            }
            finally {
                $script:ActiveSession = $null
            }

            $lines = @(Get-DiagnosticLine -Output $captured)

            @($lines | Where-Object { $_ -match '\[GRAPH\]' }).Count | Should -Be 0
            $script:GraphCallCount | Should -Be 1
        }

        It 'never traces tokens, authorization headers or request bodies' {
            $script:DiagnosticOutput = $true
            $script:ActiveSession = [pscustomobject]@{
                Engine    = [pscustomobject]@{}
                TenantId  = '00000000-0000-0000-0000-0000000000a1'
                TenantFqdn = 'master.example.com'
            }
            $script:GovernanceEngineModule = $null

            Mock Invoke-AzureApiRequest {
                [pscustomobject]@{
                    Success    = $true
                    StatusCode = 200
                    Body       = [pscustomobject]@{ value = @() }
                    Headers    = @{ 'request-id' = 'req-1234' }
                }
            }

            try {
                $captured = @(Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/directory/tenantGovernance/governanceRequests' -Body @{ secret = 'Bearer eyJhbGciOiJIUzI1NiJ9.payload.signature' } *>&1)
            }
            finally {
                $script:ActiveSession = $null
            }

            $joined = (@(Get-DiagnosticLine -Output $captured)) -join [Environment]::NewLine

            $joined | Should -Not -Match 'eyJhbGciOiJIUzI1NiJ9'
            $joined | Should -Not -Match '(?i)authorization:'
        }
    }

    Context 'template inventory phase tracing' {
        It 'reports the completed template inventory as a phase line only with -Diagnostic' {
            $script:DiagnosticOutput = $true
            $captured = @(Write-GovernanceTrace -Category PHASE -Message 'Template-Inventar abgeschlossen: 7 Einträge' *>&1)
            $lines = @(Get-DiagnosticLine -Output $captured)

            $lines | Should -Contain '[PHASE] Template-Inventar abgeschlossen: 7 Einträge'
        }
    }

    Context 'public parameter preservation' {
        It 'keeps -Diagnostic on every focused entry script' {
            $entryScripts = @(
                'Approve-GovernanceRelationshipRequest.ps1'
                'Compare-GovernanceRelationship.ps1'
                'Find-GovernanceRelationshipCandidate.ps1'
                'Find-GovernanceTenantOnboardingCandidate.ps1'
                'Get-GovernanceRelationship.ps1'
                'Get-GovernanceTemplate.ps1'
                'Invoke-GovernanceHandshake.ps1'
                'Invoke-GovernanceRelationship.ps1'
                'Invoke-GovernanceTenantOnboarding.ps1'
                'New-GovernanceRelationshipRequest.ps1'
                'Remove-GovernanceRelationshipCandidate.ps1'
                'Update-GovernanceRelationship.ps1'
                'Start-GovernanceToolkit.ps1'
            )

            foreach ($entryScript in $entryScripts) {
                $path = Join-Path -Path $script:RelationshipsRoot -ChildPath $entryScript
                $tokens = $null
                $parseErrors = $null
                $ast = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref] $tokens, [ref] $parseErrors)
                $parameter = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq 'Diagnostic' }

                $parameter | Should -Not -BeNullOrEmpty -Because "$entryScript must keep -Diagnostic"
                $parameter.StaticType.Name | Should -Be 'SwitchParameter' -Because "$entryScript must keep -Diagnostic as a switch"
            }
        }

        It 'keeps the [D] Diagnosedetails error dialog unchanged' {
            $consoleText = [System.IO.File]::ReadAllText((Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1'))

            $consoleText | Should -Match '\[D\] Diagnosedetails anzeigen'
            $consoleText | Should -Match '\[R\] Vorgang erneut versuchen'
            $consoleText | Should -Match '\[H\] Zurück zum Hauptmenü'
            $consoleText | Should -Not -Match '\[T\] Technische Diagnose'

            # Der Fehlerdialog bietet weiterhin nur Diagnosedetails, Wiederholung und Rückkehr an. Die interaktive
            # Ausgabedetails-Aktion [D] gehört ausschließlich zum Abschlussblock und niemals zum Fehlerdialog.
            $errorDialogAst = [System.Management.Automation.Language.Parser]::ParseFile(
                (Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1'),
                [ref] $null,
                [ref] $null
            )
            $errorDialogFunction = $errorDialogAst.FindAll({
                    param($node)

                    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                    $node.Name -eq 'Invoke-GovernanceErrorDecision'
                }, $true)

            $errorDialogFunction.Count | Should -Be 1
            $errorDialogText = $errorDialogFunction[0].Extent.Text
            $errorDialogText | Should -Not -Match '\[D\] Ausgabedetails'
            $errorDialogText | Should -Not -Match 'Show-GovernanceOperationDetails'
        }
    }

    Context 'structured results and safety information' {
        It 'keeps the structured template objects identical with and without -Diagnostic' {
            $template = [pscustomobject]@{
                Id               = 'tpl-bnk-0'
                DisplayName      = 'Bnk-Tier0-01'
                Version          = 4
                RoleCount        = 2
                ApplicationCount = 1
                TemplateManagementState = 'ManagedTemplate'
                delegatedAdministrationRoleAssignments = @(
                    [pscustomobject]@{ group = [pscustomobject]@{ id = 'g1' }; roleTemplates = @([pscustomobject]@{ id = 'r1' }) }
                )
                multiTenantApplicationsToProvision = @(
                    [pscustomobject]@{ appId = 'app-1' }
                )
            }
            $before = $template | ConvertTo-Json -Depth 10 -Compress

            $script:DiagnosticOutput = $false
            $null = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template @($template) *>&1
            $script:ConsoleLastLineKind = 'Text'
            $script:DiagnosticOutput = $true
            $null = Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template @($template) *>&1

            ($template | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        }

        It 'keeps confirmation IDs, blocked reasons and pending information visible without -Diagnostic' {
            $script:DiagnosticOutput = $false
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Blocked'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 1
                    RelationshipsVerified = 0
                    BlockedItems          = 1
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @(
                        [pscustomobject]@{
                            State                    = 'Blocked'
                            InitialRelationshipState = 'Missing'
                            MemberName               = 'Member 1'
                            MemberTenantFqdn         = 'member1.example.com'
                            TemplateDisplayName      = 'Bnk-Tier0-01'
                            Reason                   = 'Keine gültige Option-[4]-Bewertung'
                        }
                    )
                }
            )

            $lines = @(Get-DiagnosticLine -Output (Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1))

            $lines | Should -Contain 'BLOCKIERTE ELEMENTE'
            @($lines | Where-Object { $_ -match 'Grund:\s+Keine gültige Option-\[4\]-Bewertung' }).Count | Should -Be 1
            $lines | Should -Contain 'NÄCHSTE SCHRITTE'
        }
    }
}

Describe 'Concise normal completion summaries (task 2)' {
    BeforeAll {
        function Get-CompletionLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }

        function New-CompletionOutcome {
            param(
                [hashtable] $Property = @{}
            )

            return [pscustomobject] $Property
        }
    }

    BeforeEach {
        $script:ConsoleLastLineKind = 'Text'
        $script:ConsoleWidthOverride = 400
        $script:DiagnosticOutput = $false
    }

    AfterEach {
        $script:ConsoleWidthOverride = 400
        $script:DiagnosticOutput = $false
    }

    Context 'outcome classification and precedence' {
        It 'classifies a fully successful run as Erfolgreich' {
            $metric = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 2; NoAction = 0; Found = 2 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Erfolgreich'
        }

        It 'classifies a mixed run with one failure and one success as Teilweise erfolgreich' {
            $metric = @{ Failed = 1; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 1; NoAction = 0; Found = 2 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Teilweise erfolgreich'
        }

        It 'classifies a run with only failures as Fehlgeschlagen' {
            $metric = @{ Failed = 2; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 0; NoAction = 0; Found = 2 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Fehlgeschlagen'
        }

        It 'classifies blocked work without success as Blockiert and with success as Teilweise erfolgreich' {
            $blockedOnly = @{ Failed = 0; Blocked = 2; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 0; NoAction = 0; Found = 2 }
            $blockedMixed = @{ Failed = 0; Blocked = 1; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 1; NoAction = 0; Found = 2 }

            Get-GovernanceCompletionOutcome -Metric $blockedOnly | Should -BeExactly 'Blockiert'
            Get-GovernanceCompletionOutcome -Metric $blockedMixed | Should -BeExactly 'Teilweise erfolgreich'
        }

        It 'classifies pending approvals before skipped and no-action states' {
            $metric = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 2; Skipped = 1; Succeeded = 0; NoAction = 1; Found = 3 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Genehmigung ausstehend'
        }

        It 'classifies skipped work without success as Übersprungen' {
            $metric = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 0; Skipped = 2; Succeeded = 0; NoAction = 0; Found = 2 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Übersprungen'
        }

        It 'classifies a genuine no-action run as Keine Änderungen erforderlich' {
            $metric = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 0; NoAction = 1; Found = 1 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Keine Änderungen erforderlich'
        }

        It 'classifies an empty read-only inventory as Keine Ergebnisse' {
            $metric = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 0; NoAction = 0; Found = 0 }

            Get-GovernanceCompletionOutcome -Metric $metric | Should -BeExactly 'Keine Ergebnisse'
        }

        It 'uses operation-specific vocabulary for comparison and cleanup' {
            $noAction = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 0; NoAction = 1; Found = 1 }
            $actionable = @{ Failed = 0; Blocked = 0; Partial = 0; Pending = 0; Skipped = 0; Succeeded = 1; NoAction = 0; Found = 1 }

            Get-GovernanceCompletionOutcome -Metric $noAction -Vocabulary @{ NoAction = 'Keine Abweichungen' } |
                Should -BeExactly 'Keine Abweichungen'
            Get-GovernanceCompletionOutcome -Metric $actionable -Vocabulary @{ Success = 'Handlungsbedarf' } |
                Should -BeExactly 'Handlungsbedarf'
            Get-GovernanceCompletionOutcome -Metric $noAction -Vocabulary @{ NoAction = 'Keine Bereinigung erforderlich' } |
                Should -BeExactly 'Keine Bereinigung erforderlich'
        }
    }

    Context 'shared completion formatter' {
        It 'renders the outcome line directly below the operation line' {
            $ui = New-FakeHostUi -Answers @('H')
            $summary = @(
                Format-GovernanceCompletionSummaryItem -Label 'Templates gefunden' -Count 7
            )
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Outcome 'Erfolgreich' -Summary $summary -HostUi $ui *>&1
            )
            $lines = @(Get-CompletionLine -Output $captured)

            $lines | Should -Contain 'AUSGABE ABGESCHLOSSEN'
            $lines | Should -Contain 'Vorgang: Governance Policy Templates anzeigen'
            $lines | Should -Contain 'Ergebnis: Erfolgreich'
            $lines | Should -Contain 'Templates gefunden: 7'
            $lines.IndexOf('Vorgang: Governance Policy Templates anzeigen') |
                Should -BeLessThan $lines.IndexOf('Ergebnis: Erfolgreich')
            $lines.IndexOf('Ergebnis: Erfolgreich') |
                Should -BeLessThan $lines.IndexOf('Templates gefunden: 7')
            $lines | Should -Contain '[H] Hauptmenü'
        }

        It 'omits optional zero counters and keeps mandatory counters visible' {
            $ui = New-FakeHostUi -Answers @('H')
            $summary = @(
                Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count 1
                Format-GovernanceCompletionSummaryItem -Label 'Member aktualisiert' -Count 0 -Optional
                Format-GovernanceCompletionSummaryItem -Label 'Blockierte Elemente' -Count 0 -Optional
            )
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Outcome 'Keine Änderungen erforderlich' -Summary $summary -HostUi $ui *>&1
            )
            $lines = @(Get-CompletionLine -Output $captured)

            $lines | Should -Contain 'Member geprüft: 1'
            @($lines | Where-Object { $_ -like 'Member aktualisiert:*' }).Count | Should -Be 0
            @($lines | Where-Object { $_ -like 'Blockierte Elemente:*' }).Count | Should -Be 0
        }

        It 'keeps nonzero optional counters visible' {
            $ui = New-FakeHostUi -Answers @('H')
            $summary = @(
                Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count 2
                Format-GovernanceCompletionSummaryItem -Label 'Blockierte Elemente' -Count 3 -Optional
            )
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Outcome 'Blockiert' -Summary $summary -HostUi $ui *>&1
            )
            $lines = @(Get-CompletionLine -Output $captured)

            (Get-CounterItem $lines) | Should -Contain 'Blockierte Elemente: 3'
        }

        It 'renders the completion block within <Width> columns' -ForEach @(
            @{ Width = 80 }
            @{ Width = 100 }
            @{ Width = 120 }
        ) {
            $script:ConsoleWidthOverride = $Width
            $ui = New-FakeHostUi -Answers @('H')
            $summary = @(
                Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count 12
                Format-GovernanceCompletionSummaryItem -Label 'Member aktualisiert' -Count 4 -Optional
                Format-GovernanceCompletionSummaryItem -Label 'Beziehungen aktualisiert' -Count 9 -Optional
                Format-GovernanceCompletionSummaryItem -Label 'Offene Requests' -Count 2 -Optional
                Format-GovernanceCompletionSummaryItem -Label 'Blockierte Elemente' -Count 1 -Optional
            )
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen aktualisieren' -Outcome 'Teilweise erfolgreich' -Summary $summary -HostUi $ui *>&1
            )
            $raw = @(Get-CapturedConsoleLines -Output $captured)

            @($raw | Where-Object { $_.Length -gt $Width }).Count | Should -Be 0
        }

        It 'does not repeat the no-action message inside the completion block' {
            $ui = New-FakeHostUi -Answers @('H')
            $summary = @(
                Format-GovernanceCompletionSummaryItem -Label 'Member geprüft' -Count 1
            )
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen aktualisieren' -Outcome 'Keine Änderungen erforderlich' -Summary $summary -HostUi $ui *>&1
            )
            $lines = @(Get-CompletionLine -Output $captured)

            @($lines | Where-Object { $_ -eq 'Keine Änderungen erforderlich.' }).Count | Should -Be 0
            $lines | Should -Contain 'Ergebnis: Keine Änderungen erforderlich'
        }
    }

    Context 'option 1 onboarding completion' {
        It 'summarises a successful onboarding with created relationships' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'Onboarded' -RelationshipsVerified 3
                    New-GovernanceOnboardingResult -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'Onboarded' -RelationshipsVerified 3
                )
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '1' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Erfolgreich'
            $counts['Member geprüft'] | Should -Be 2
            $counts['Member onboardet'] | Should -Be 2
            $counts['Beziehungen erstellt'] | Should -Be 6
        }

        It 'reports pending onboarding as Genehmigung ausstehend' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'PendingOnboarding' -Reason 'RolePropagationPending'
                )
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '1' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Genehmigung ausstehend'
        }

        It 'keeps a failed Member visible and never reports success' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'Failed' -Error 'Failure'
                )
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '1' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Fehlgeschlagen'
            $counts['Fehlgeschlagen'] | Should -Be 1
        }

        It 'reports a mixed onboarding as Teilweise erfolgreich' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'Onboarded' -RelationshipsVerified 1
                    New-GovernanceOnboardingResult -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -Status 'Failed' -Error 'Failure'
                )
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '1' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Teilweise erfolgreich'
        }
    }

    Context 'option 2 template inventory completion' {
        It 'counts the complete inventory by template state' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    [pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' }
                    [pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' }
                    [pscustomobject]@{ TemplateManagementState = 'UntrackedTemplate' }
                    [pscustomobject]@{ TemplateManagementState = 'DefaultTemplate' }
                )
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '2' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Erfolgreich'
            $counts['Templates gefunden'] | Should -Be 4
            $counts['Verwaltet'] | Should -Be 2
            $counts['Nicht nachverfolgt'] | Should -Be 1
            $counts['System'] | Should -Be 1
        }

        It 'reports an empty inventory as Keine Ergebnisse' {
            $outcome = New-CompletionOutcome -Property @{ Output = @() }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '2' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Keine Ergebnisse'
        }

        It 'keeps malformed template data visible as a counter' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    [pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' }
                    [pscustomobject]@{ TemplateManagementState = 'MalformedManagedTemplate' }
                )
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '2' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $counts['Fehlerhafte Daten'] | Should -Be 1
        }
    }

    Context 'option 3 relationship inventory completion' {
        It 'separates relationship, configured Member and unconfigured tenant counts' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    [pscustomobject]@{ RelationshipId = 'rel-1'; GovernedTenantId = 'id-1'; MemberConfigurationState = 'Konfiguriert' }
                    [pscustomobject]@{ RelationshipId = 'rel-2'; GovernedTenantId = 'id-1'; MemberConfigurationState = 'Konfiguriert' }
                    [pscustomobject]@{ RelationshipId = 'rel-3'; GovernedTenantId = 'id-2'; MemberConfigurationState = 'Nicht konfiguriert' }
                )
                SelectedMember = $null
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '3' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Erfolgreich'
            $counts['Beziehungen gefunden'] | Should -Be 3
            $counts['Konfigurierte Tenants'] | Should -Be 1
            $counts['Nicht konfigurierte Tenants'] | Should -Be 1
        }

        It 'reports an empty relationship inventory as Keine Ergebnisse' {
            $outcome = New-CompletionOutcome -Property @{ Output = @(); SelectedMember = $null }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '3' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Keine Ergebnisse'
        }

        It 'keeps ambiguous Member configurations visible' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    [pscustomobject]@{ RelationshipId = 'rel-1'; GovernedTenantId = 'id-1'; MemberConfigurationState = 'Mehrdeutig' }
                )
                SelectedMember = $null
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '3' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $counts['Mehrdeutige Tenants'] | Should -Be 1
        }
    }

    Context 'option 4 comparison completion' {
        It 'reports Keine Abweichungen for a completely current comparison' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ AssessmentState = 'Maintenance' })
                ProcessedMembers = 1
                ActionableMembers = 0
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers = 0
                FailedMembers = 0
                Missing = 0
                Stale = 0
                PendingRequest = 0
                Orphan = 0
                Empty = 0
                OtherGroup = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '4' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Keine Abweichungen'
        }

        It 'reports Handlungsbedarf with stale and missing relationship counts' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ AssessmentState = 'Maintenance' })
                ProcessedMembers = 2
                ActionableMembers = 2
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers = 0
                FailedMembers = 0
                Missing = 1
                Stale = 3
                PendingRequest = 0
                Orphan = 0
                Empty = 0
                OtherGroup = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '4' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Handlungsbedarf'
            $counts['Member geprüft'] | Should -Be 2

            # Der Abschlussblock fasst nur den Vorgang zusammen; die Vergleichsbefunde erklärt der Vergleichsbericht.
            $counts.ContainsKey('Veraltete Beziehungen') | Should -BeFalse
            $counts.ContainsKey('Fehlende Beziehungen') | Should -BeFalse
            $counts.ContainsKey('Member mit Handlungsbedarf') | Should -BeFalse
        }

        It 'never reports Keine Abweichungen when Orphan or Empty findings exist' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ AssessmentState = 'Maintenance' })
                ProcessedMembers = 1
                ActionableMembers = 1
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers = 0
                FailedMembers = 0
                Missing = 0
                Stale = 0
                PendingRequest = 0
                Orphan = 1
                Empty = 1
                OtherGroup = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '4' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Handlungsbedarf'
            $counts['Member geprüft'] | Should -Be 1
            $counts.ContainsKey('Verwaiste Beziehungen') | Should -BeFalse
            $counts.ContainsKey('Leere Beziehungen') | Should -BeFalse
        }

        It 'keeps OtherGroup findings visible without treating them as work' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ AssessmentState = 'Maintenance' })
                ProcessedMembers = 1
                ActionableMembers = 0
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers = 0
                FailedMembers = 0
                Missing = 0
                Stale = 0
                PendingRequest = 0
                Orphan = 0
                Empty = 0
                OtherGroup = 2
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '4' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Keine Abweichungen'
            $counts['Member geprüft'] | Should -Be 1
            $counts.ContainsKey('Andere Gruppe') | Should -BeFalse
        }

        It 'reports a failed assessment as Fehlgeschlagen and keeps the failure count' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ AssessmentState = 'Failed' })
                ProcessedMembers = 1
                ActionableMembers = 0
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers = 0
                FailedMembers = 1
                Missing = 0
                Stale = 0
                PendingRequest = 0
                Orphan = 0
                Empty = 0
                OtherGroup = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '4' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Fehlgeschlagen'
            $counts['Member geprüft'] | Should -Be 1
            $counts.ContainsKey('Fehlgeschlagene Member') | Should -BeFalse
        }
    }

    Context 'option 5 update completion' {
        It 'reports Keine Änderungen erforderlich for a completely current Member' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Current' })
                ProcessedMembers = 1
                UpdatedMembers = 0
                CurrentMembers = 1
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 0
                SkippedMembers = 0
                BlockedMembers = 0
                BlockedItems = 0
                ExcludedItems = 0
                FailedMembers = 0
                RequestsStillPending = 0
                RelationshipsVerified = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Keine Änderungen erforderlich'
        }

        It 'reports a successful update with updated Members and verified relationships' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Updated' })
                ProcessedMembers = 2
                UpdatedMembers = 2
                CurrentMembers = 0
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 0
                SkippedMembers = 0
                BlockedMembers = 0
                BlockedItems = 0
                ExcludedItems = 0
                FailedMembers = 0
                RequestsStillPending = 0
                RelationshipsVerified = 3
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Erfolgreich'
            $counts['Member aktualisiert'] | Should -Be 2
            $counts['Beziehungen aktualisiert'] | Should -Be 3
        }

        It 'reports pending approval when requests remain open' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'PendingApproval' })
                ProcessedMembers = 1
                UpdatedMembers = 0
                CurrentMembers = 0
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 1
                SkippedMembers = 0
                BlockedMembers = 0
                BlockedItems = 0
                ExcludedItems = 0
                FailedMembers = 0
                RequestsStillPending = 2
                RelationshipsVerified = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Genehmigung ausstehend'
            $counts['Offene Requests'] | Should -Be 2
        }

        It 'reports blocked work and keeps the blocked item count visible' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Blocked' })
                ProcessedMembers = 1
                UpdatedMembers = 0
                CurrentMembers = 0
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 0
                SkippedMembers = 0
                BlockedMembers = 1
                BlockedItems = 2
                ExcludedItems = 0
                FailedMembers = 0
                RequestsStillPending = 0
                RelationshipsVerified = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Blockiert'
            $counts['Blockierte Elemente'] | Should -Be 2
        }

        It 'reports a failed Member as Fehlgeschlagen' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Failed' })
                ProcessedMembers = 1
                UpdatedMembers = 0
                CurrentMembers = 0
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 0
                SkippedMembers = 0
                BlockedMembers = 0
                BlockedItems = 0
                ExcludedItems = 0
                FailedMembers = 1
                RequestsStillPending = 0
                RelationshipsVerified = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Fehlgeschlagen'
        }

        It 'reports partial success when one Member updated and one failed' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Updated' }, [pscustomobject]@{ Status = 'Failed' })
                ProcessedMembers = 2
                UpdatedMembers = 1
                CurrentMembers = 0
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 0
                SkippedMembers = 0
                BlockedMembers = 0
                BlockedItems = 0
                ExcludedItems = 0
                FailedMembers = 1
                RequestsStillPending = 0
                RelationshipsVerified = 1
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Teilweise erfolgreich'
        }

        It 'keeps OtherGroup exclusions visible without treating them as failures' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Current' })
                ProcessedMembers = 1
                UpdatedMembers = 0
                CurrentMembers = 1
                PartiallyUpdatedMembers = 0
                PendingApprovalMembers = 0
                SkippedMembers = 0
                BlockedMembers = 0
                BlockedItems = 0
                ExcludedItems = 2
                FailedMembers = 0
                RequestsStillPending = 0
                RelationshipsVerified = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $counts['Ausgeschlossene Elemente'] | Should -Be 2
        }
    }

    Context 'option 6 cleanup completion' {
        It 'reports a verified termination as Erfolgreich' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Terminated' })
                ProcessedMembers = 1
                CleanedMembers = 1
                PartiallyCleanedMembers = 0
                TerminatedRelationships = 2
                DeclinedCandidates = 0
                BlockedItems = 0
                StateChangedCandidates = 0
                UnverifiedTerminations = 0
                FailedCandidates = 0
                NotAttemptedCandidates = 0
                MembersWithoutCandidates = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Erfolgreich'
            $counts['Member bereinigt'] | Should -Be 1
            $counts['Beziehungen beendet'] | Should -Be 2
        }

        It 'never counts an unverified termination as a verified termination' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'PartiallyTerminated' })
                ProcessedMembers = 1
                CleanedMembers = 0
                PartiallyCleanedMembers = 1
                TerminatedRelationships = 1
                DeclinedCandidates = 0
                BlockedItems = 0
                StateChangedCandidates = 0
                UnverifiedTerminations = 1
                FailedCandidates = 0
                NotAttemptedCandidates = 0
                MembersWithoutCandidates = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Teilweise erfolgreich'
            $counts['Beziehungen beendet'] | Should -Be 1
            $counts['Beendigungen nicht verifiziert'] | Should -Be 1
        }

        It 'reports blocked candidates as Blockiert and keeps the reason count' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Blocked' })
                ProcessedMembers = 1
                CleanedMembers = 0
                PartiallyCleanedMembers = 0
                TerminatedRelationships = 0
                DeclinedCandidates = 0
                BlockedItems = 1
                StateChangedCandidates = 0
                UnverifiedTerminations = 0
                FailedCandidates = 0
                NotAttemptedCandidates = 0
                MembersWithoutCandidates = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Blockiert'
            $counts['Blockierte Elemente'] | Should -Be 1
        }

        It 'reports Keine Bereinigung erforderlich when no candidates exist' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'NoCandidates' })
                ProcessedMembers = 1
                CleanedMembers = 0
                PartiallyCleanedMembers = 0
                TerminatedRelationships = 0
                DeclinedCandidates = 0
                BlockedItems = 0
                StateChangedCandidates = 0
                UnverifiedTerminations = 0
                FailedCandidates = 0
                NotAttemptedCandidates = 0
                MembersWithoutCandidates = 1
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Keine Bereinigung erforderlich'
        }

        It 'keeps declined and changed-state candidates visible' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Declined' })
                ProcessedMembers = 1
                CleanedMembers = 0
                PartiallyCleanedMembers = 0
                TerminatedRelationships = 0
                DeclinedCandidates = 1
                BlockedItems = 0
                StateChangedCandidates = 1
                UnverifiedTerminations = 0
                FailedCandidates = 0
                NotAttemptedCandidates = 0
                MembersWithoutCandidates = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome $outcome
            $counts = @{}

            foreach ($entry in @($presentation.Summary)) {
                $counts[[string] $entry.Label] = [int] $entry.Count
            }

            $presentation.Outcome | Should -BeExactly 'Übersprungen'
            $counts['Abgelehnte Kandidaten'] | Should -Be 1
            $counts['Status geändert'] | Should -Be 1
        }

        It 'reports a failed termination as Fehlgeschlagen' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Failed' })
                ProcessedMembers = 1
                CleanedMembers = 0
                PartiallyCleanedMembers = 0
                TerminatedRelationships = 0
                DeclinedCandidates = 0
                BlockedItems = 0
                StateChangedCandidates = 0
                UnverifiedTerminations = 0
                FailedCandidates = 1
                NotAttemptedCandidates = 0
                MembersWithoutCandidates = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome $outcome

            $presentation.Outcome | Should -BeExactly 'Fehlgeschlagen'
        }
    }

    Context 'regression of unchanged behaviour' {
        It 'returns no presentation for operations outside the visible range' {
            $outcome = New-CompletionOutcome -Property @{ Output = @() }

            Get-GovernanceOperationCompletionPresentation -Selection '7' -Outcome $outcome | Should -BeNullOrEmpty
            Get-GovernanceOperationCompletionPresentation -Selection '9' -Outcome $outcome | Should -BeNullOrEmpty
        }

        It 'keeps the structured result objects unchanged after building the presentation' {
            $outcome = New-CompletionOutcome -Property @{
                Output = @(
                    New-GovernanceOnboardingResult -MemberName 'Member 1' -MemberTenantFqdn 'member1.example.com' -Status 'Onboarded' -RelationshipsVerified 2
                )
                ProcessedMembers = 1
            }
            $before = $outcome | ConvertTo-Json -Depth 10 -Compress

            $null = Get-GovernanceOperationCompletionPresentation -Selection '1' -Outcome $outcome

            ($outcome | ConvertTo-Json -Depth 10 -Compress) | Should -BeExactly $before
        }

        It 'never calls Microsoft Graph while building or rendering the completion' {
            Mock Invoke-Graph { throw 'Completion presentation must not call Graph.' }
            Mock Connect-GovernanceTenant { throw 'Completion presentation must not authenticate.' }
            $outcome = New-CompletionOutcome -Property @{
                Output = @([pscustomobject]@{ Status = 'Current' })
                ProcessedMembers = 1
                CurrentMembers = 1
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome $outcome
            $ui = New-FakeHostUi -Answers @('H')

            $null = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Outcome $presentation.Outcome -Summary $presentation.Summary -HostUi $ui *>&1
            )

            Should -Invoke Invoke-Graph -Times 0 -Exactly
            Should -Invoke Connect-GovernanceTenant -Times 0 -Exactly
        }

        It 'keeps the option 5 concise no-action result free of the duplicated notice when suppressed' {
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @([pscustomobject]@{ State = 'Current' })
                }
            )
            $captured = @(Write-GovernanceMaintenanceUpdateSummary -Result $results -SuppressNoActionNotice *>&1)
            $lines = @(Get-CompletionLine -Output $captured)

            $lines | Should -Contain 'AKTUALISIERUNGSERGEBNIS'
            (Get-CounterItem $lines) | Should -Contain 'Member geprüft: 1'
            @($lines | Where-Object { $_ -eq 'Keine Änderungen erforderlich.' }).Count | Should -Be 0
        }

        It 'keeps the option 5 concise no-action notice by default' {
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @([pscustomobject]@{ State = 'Current' })
                }
            )
            $captured = @(Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1)
            $lines = @(Get-CompletionLine -Output $captured)

            $lines | Should -Contain 'Keine Änderungen erforderlich.'
        }
    }
}

Describe 'Interactive Ausgabedetails (task 3)' {
    BeforeAll {
        function Get-DetailLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }

        function New-DetailTemplate {
            param(
                [string] $Id = 'tpl-1',
                [string] $DisplayName = 'Bnk-Tier0-01',
                [int] $Version = 4,
                [string] $State = 'ManagedTemplate',
                [object[]] $Role = @(),
                [object[]] $Application = @()
            )

            return [pscustomobject]@{
                Id                                     = $Id
                DisplayName                            = $DisplayName
                Description                            = 'Testtemplate'
                Version                                = $Version
                Tier                                   = 'Tier0'
                Part                                   = 1
                TemplateManagementState                = $State
                ManagedPrefix                          = 'Bnk'
                ManagedGroup                           = 'Bnk'
                RoleAssignmentsAvailable               = $true
                RoleAssignmentsState                   = 'Available'
                RoleAssignmentsIssue                   = ''
                ApplicationAssignmentsAvailable        = $true
                ApplicationAssignmentsState            = 'Available'
                ApplicationAssignmentsIssue            = ''
                delegatedAdministrationRoleAssignments = [object[]] $Role
                multiTenantApplicationsToProvision     = [object[]] $Application
                OriginalObject                         = [pscustomobject]@{ id = $Id }
            }
        }

        function New-DetailRelationship {
            param(
                [string] $RelationshipId = 'rel-1',
                [string] $GovernedTenantId = '00000000-0000-0000-0000-0000000000b2',
                [string] $GovernedTenantName = 'Member 1',
                [string] $MemberName = 'Member 1',
                [string] $MemberTenantFqdn = 'member1.example.com',
                [string] $ConfigurationState = 'Konfiguriert',
                [string] $TemplateId = 'tpl-1',
                [string] $TemplateName = 'Bnk-Tier0-01',
                [int] $Version = 4,
                [string] $Status = 'active'
            )

            return [pscustomobject]@{
                RelationshipId            = $RelationshipId
                Status                    = $Status
                DisplayName               = $TemplateName
                GoverningTenantId         = '00000000-0000-0000-0000-0000000000a1'
                GovernedTenantId          = $GovernedTenantId
                GovernedTenantName        = $GovernedTenantName
                MemberName                = $MemberName
                MemberTenantFqdn          = $MemberTenantFqdn
                MemberOrder               = 1
                PolicyTemplateId          = $TemplateId
                PolicyTemplateDisplayName = $TemplateName
                PolicyTemplateVersion     = $Version
                CreatedDateTime           = [DateTime]::UtcNow
                RelationshipType          = 'governance'
                CreatedType               = 'default'
                DelegatedRoleSnapshot     = @()
                ApplicationSnapshot       = @()
                MemberConfigurationState  = $ConfigurationState
                TemplateManagementState   = 'ManagedTemplate'
                TemplateExists            = $true
                IsSystemRelationship      = $false
                OriginalObject            = [pscustomobject]@{ id = $RelationshipId }
            }
        }
    }

    Context 'completion navigation' {
        It 'offers [D] Ausgabedetails above [H] Hauptmenü for the visible operations 1 to 6' -ForEach @(
            '1', '2', '3', '4', '5', '6'
        ) {
            $ui = New-FakeHostUi -Answers @('H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Selection $_ -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain '[D] Ausgabedetails'
            $lines | Should -Contain '[H] Hauptmenü'
            $lines.IndexOf('[D] Ausgabedetails') | Should -BeLessThan $lines.IndexOf('[H] Hauptmenü')
            $ui.ReadCount | Should -Be 1
        }

        It 'keeps the completion block without [D] for operations outside 1 to 6' -ForEach @(
            '7', '8', '9', '10', '11', ''
        ) {
            $ui = New-FakeHostUi -Answers @('H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Selection $_ -ResultCount 1 -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Not -Contain '[D] Ausgabedetails'
            $lines | Should -Contain '[H] Hauptmenü'
            $ui.ReadCount | Should -Be 1
        }

        It 'opens the details view on D and returns to the summary on Z without rerunning the operation' {
            $ui = New-FakeHostUi -Answers @('D', 'Z', 'H')
            $template = New-DetailTemplate
            $result = [pscustomobject]@{ Output = @($template) }
            $context = [pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = @($template) }
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Outcome 'Erfolgreich' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            @($lines | Where-Object { $_ -eq 'AUSGABEDETAILS' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq 'AUSGABE ABGESCHLOSSEN' }).Count | Should -Be 2
            $lines | Should -Contain '[Z] Zurück zur Zusammenfassung'
            $lines | Should -Contain '[H] Hauptmenü'
            $lines | Should -Contain 'HAUPTMENÜ'
            $ui.ReadCount | Should -Be 3
        }

        It 'alternates between summary and details repeatedly without rerunning the operation' {
            $ui = New-FakeHostUi -Answers @('D', 'Z', 'D', 'Z', 'H')
            $template = New-DetailTemplate
            $result = [pscustomobject]@{ Output = @($template) }
            $context = [pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = @($template) }
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            @($lines | Where-Object { $_ -eq 'AUSGABEDETAILS' }).Count | Should -Be 2
            @($lines | Where-Object { $_ -eq 'AUSGABE ABGESCHLOSSEN' }).Count | Should -Be 3
            $ui.ReadCount | Should -Be 5
        }

        It 'returns directly to the main menu from the details view on H' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $template = New-DetailTemplate
            $result = [pscustomobject]@{ Output = @($template) }
            $context = [pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = @($template) }
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'HAUPTMENÜ'
            @($lines | Where-Object { $_ -eq 'AUSGABE ABGESCHLOSSEN' }).Count | Should -Be 1
            $ui.ReadCount | Should -Be 2
        }

        It 'repeats the summary prompt for invalid input and names both actions' {
            $ui = New-FakeHostUi -Answers @('', 'x', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Selection '4' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            @($lines | Where-Object { $_ -match 'Bitte \[D\] für die Ausgabedetails oder \[H\] für das Hauptmenü eingeben\.' }).Count |
                Should -Be 2
            $ui.ReadCount | Should -Be 3
        }

        It 'repeats the details prompt for invalid input and names both actions' {
            $ui = New-FakeHostUi -Answers @('D', 'x', 'Z', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Selection '4' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            @($lines | Where-Object { $_ -match 'Bitte \[Z\] für die Zusammenfassung oder \[H\] für das Hauptmenü eingeben\.' }).Count |
                Should -Be 1
            $ui.ReadCount | Should -Be 4
        }

        It 'keeps the existing [H] warning for operations without details' {
            $ui = New-FakeHostUi -Answers @('', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -ResultCount 0 -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            @($lines | Where-Object { $_ -match 'Bitte \[H\] eingeben, um zum Hauptmenü zurückzukehren\.' }).Count | Should -Be 1
        }
    }

    Context 'result retention and read-only rendering' {
        It 'renders the retained result without rerunning the operation or reading Graph' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $template = New-DetailTemplate
            $result = [pscustomobject]@{ Output = @($template) }
            $context = [pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = @($template) }

            Mock Invoke-AzureApiRequest { throw 'Graph must not be called from the details view.' }
            Mock Invoke-GovernanceToolkitScript { throw 'No focused script may run from the details view.' }

            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'AUSGABEDETAILS'
            Should -Invoke Invoke-AzureApiRequest -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        }

        It 'does not mutate the retained structured result while rendering details' {
            $ui = New-FakeHostUi -Answers @('D', 'Z', 'H')
            $template = New-DetailTemplate
            $result = [pscustomobject]@{ Output = @($template) }
            $context = [pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = @($template) }
            $before = ($result | ConvertTo-Json -Depth 8 -Compress)

            $null = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )

            ($result | ConvertTo-Json -Depth 8 -Compress) | Should -BeExactly $before
            $result.Output.Count | Should -Be 1
            $result.Output[0].Id | Should -BeExactly 'tpl-1'
        }

        It 'restores the operational detail gate after the details view' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Selection '4' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $null = $captured

            $script:OperationalDetailOutput | Should -BeFalse
        }

        It 'shows a clear notice instead of fabricating details when no structured result exists' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Test' -Selection '4' -Result $null -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'AUSGABEDETAILS'
            $lines | Should -Contain 'Keine Vergleichsergebnisse vorhanden.'
        }
    }
}
Describe 'Interactive Ausgabedetails per operation (task 3)' {
    BeforeAll {
        function Get-DetailLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }

        function New-DetailTemplate {
            param(
                [string] $Id = 'tpl-1',
                [string] $DisplayName = 'Bnk-Tier0-01',
                [int] $Version = 4,
                [string] $State = 'ManagedTemplate',
                [object[]] $Role = @(),
                [object[]] $Application = @()
            )

            return [pscustomobject]@{
                Id                                     = $Id
                DisplayName                            = $DisplayName
                Description                            = 'Testtemplate'
                Version                                = $Version
                Tier                                   = 'Tier0'
                Part                                   = 1
                TemplateManagementState                = $State
                ManagedPrefix                          = 'Bnk'
                ManagedGroup                           = 'Bnk'
                RoleAssignmentsAvailable               = $true
                RoleAssignmentsState                   = 'Available'
                RoleAssignmentsIssue                   = ''
                ApplicationAssignmentsAvailable        = $true
                ApplicationAssignmentsState            = 'Available'
                ApplicationAssignmentsIssue            = ''
                delegatedAdministrationRoleAssignments = [object[]] $Role
                multiTenantApplicationsToProvision     = [object[]] $Application
                OriginalObject                         = [pscustomobject]@{ id = $Id }
            }
        }

        function New-DetailRelationship {
            param(
                [string] $RelationshipId = 'rel-1',
                [string] $GovernedTenantId = '00000000-0000-0000-0000-0000000000b2',
                [string] $GovernedTenantName = 'Member 1',
                [string] $MemberName = 'Member 1',
                [string] $MemberTenantFqdn = 'member1.example.com',
                [string] $ConfigurationState = 'Konfiguriert',
                [string] $TemplateId = 'tpl-1',
                [string] $TemplateName = 'Bnk-Tier0-01',
                [int] $Version = 4,
                [string] $Status = 'active'
            )

            return [pscustomobject]@{
                RelationshipId            = $RelationshipId
                Status                    = $Status
                DisplayName               = $TemplateName
                GoverningTenantId         = '00000000-0000-0000-0000-0000000000a1'
                GovernedTenantId          = $GovernedTenantId
                GovernedTenantName        = $GovernedTenantName
                MemberName                = $MemberName
                MemberTenantFqdn          = $MemberTenantFqdn
                MemberOrder               = 1
                PolicyTemplateId          = $TemplateId
                PolicyTemplateDisplayName = $TemplateName
                PolicyTemplateVersion     = $Version
                CreatedDateTime           = [DateTime]::UtcNow
                RelationshipType          = 'governance'
                CreatedType               = 'default'
                DelegatedRoleSnapshot     = @()
                ApplicationSnapshot       = @()
                MemberConfigurationState  = $ConfigurationState
                TemplateManagementState   = 'ManagedTemplate'
                TemplateExists            = $true
                IsSystemRelationship      = $false
                OriginalObject            = [pscustomobject]@{ id = $RelationshipId }
            }
        }
    }

    Context 'option 1 onboarding details' {
        It 'renders member identity, counters and diagnostics from the retained result' {
            $result = [pscustomobject]@{
                Output = @(
                    [pscustomobject]@{
                        MemberName             = 'Member 1'
                        MemberTenantFqdn       = 'member1.example.com'
                        MemberTenantId         = '00000000-0000-0000-0000-0000000000b2'
                        Status                 = 'Onboarded'
                        Reason                 = ''
                        InvitationId           = 'inv-1'
                        InvitationCreated      = $true
                        InvitationReused       = $false
                        TemplatesRequired      = 2
                        InitialRequestsFound   = 0
                        InitialRequestsCreated = 2
                        RequestsAccepted       = 2
                        RequestsSkipped        = 0
                        RequestsFailed         = 0
                        RelationshipsExpected  = 2
                        RelationshipsVerified  = 2
                        AuthenticationIdentity = 'admin@member1.example.com'
                        Error                  = ''
                        Diagnostics            = @('Tenant member1.example.com geprüft.')
                    }
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Onboarding' -Selection '1' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AUSGABEDETAILS'
            $joined | Should -Match '\[1\] Member 1 \| member1\.example\.com \| Onboarded'
            $joined | Should -Match 'Tenant-ID: 00000000-0000-0000-0000-0000000000b2'
            $joined | Should -Match 'Einladung: inv-1 \| neu erstellt'
            (Get-CounterItem $lines) | Should -Contain 'Erwartete Beziehungen: 2'
            (Get-CounterItem $lines) | Should -Contain 'Verifizierte Beziehungen: 2'
            (Get-CounterItem $lines) | Should -Contain 'Requests erstellt: 2'
            $joined | Should -Match 'Member-Konto: admin@member1\.example\.com'
            $joined | Should -Match 'Diagnose: Tenant member1\.example\.com geprüft\.'
        }

        It 'never invents request or relationship identifiers that the onboarding result does not contain' {
            $result = [pscustomobject]@{
                Output = @(
                    [pscustomobject]@{
                        MemberName            = 'Member 1'
                        MemberTenantFqdn      = 'member1.example.com'
                        MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                        Status                = 'Onboarded'
                        RelationshipsExpected = 1
                        RelationshipsVerified = 1
                        Diagnostics           = @()
                    }
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Onboarding' -Selection '1' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Not -Match 'Request-IDs'
            $joined | Should -Not -Match 'Beziehungs-IDs'
            $joined | Should -Not -Match 'Einladung:'
        }

        It 'masks bearer tokens in onboarding error text' {
            $result = [pscustomobject]@{
                Output = @(
                    [pscustomobject]@{
                        MemberName       = 'Member 1'
                        MemberTenantFqdn = 'member1.example.com'
                        Status           = 'Failed'
                        Error            = 'Aufruf fehlgeschlagen: Authorization: Bearer eyJhbGciOiJub25lIn0.eyJzdWIiOiIxIn0.sig'
                        Diagnostics      = @()
                    }
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Onboarding' -Selection '1' -Result $result -HostUi $ui *>&1
            )
            $joined = (@(Get-DetailLine -Output $captured)) -join [Environment]::NewLine

            $joined | Should -Not -Match 'eyJhbGciOiJub25lIn0'
            $joined | Should -Match '<redacted'
        }
    }

    Context 'option 2 template details' {
        It 'renders the complete technical template details through the existing renderer' {
            $role = [pscustomobject]@{
                group        = [pscustomobject]@{ id = 'group-1'; displayName = 'Gruppe 1' }
                roleTemplates = @([pscustomobject]@{ id = 'role-1'; name = 'Rolle 1' })
            }
            $application = [pscustomobject]@{
                appId                   = 'app-1'
                objectId                = 'sp-1'
                requiredResourceAccesses = @(
                    [pscustomobject]@{
                        resourceAppId = 'res-1'
                        permissions   = @(
                            [pscustomobject]@{ id = 'perm-1'; name = 'Directory.Read.All'; type = 'Role' }
                        )
                    }
                )
            }
            $template = New-DetailTemplate -Role @($role) -Application @($application)
            $result = [pscustomobject]@{ Output = @($template) }
            $context = [pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = @($template) }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Match 'Beschreibung: Testtemplate'
            $joined | Should -Match 'Rollen-ID: role-1'
            $joined | Should -Match 'Gruppen-ID: group-1'
            $joined | Should -Match 'app-1'
            $joined | Should -Match 'sp-1'
            $joined | Should -Match 'perm-1'
        }

        It 'keeps untracked and system templates visible in the details view' {
            $managed = New-DetailTemplate -Id 'tpl-1' -DisplayName 'Bnk-Tier0-01' -State 'ManagedTemplate'
            $untracked = New-DetailTemplate -Id 'tpl-2' -DisplayName 'LAB-DirectoryReaders' -State 'UntrackedTemplate'
            $system = New-DetailTemplate -Id 'tpl-3' -DisplayName 'Default' -State 'DefaultTemplate'
            $result = [pscustomobject]@{ Output = @($managed, $untracked, $system) }
            $context = [pscustomobject]@{
                GoverningTenantFqdn = 'master.example.com'
                Template            = @($managed, $untracked, $system)
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result $result -Context $context -HostUi $ui *>&1
            )
            $joined = (@(Get-DetailLine -Output $captured)) -join [Environment]::NewLine

            $joined | Should -Match 'Bnk-Tier0-01'
            $joined | Should -Match 'LAB-DirectoryReaders'
            $joined | Should -Match 'Default'
        }

        It 'shows a clear notice when the retained template inventory is empty' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance Policy Templates anzeigen' -Selection '2' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'Keine Templates im abgeschlossenen Inventar vorhanden.'
        }
    }

    Context 'option 3 relationship details' {
        It 'renders configured and unconfigured tenants with stable identifiers' {
            $configured = New-DetailRelationship
            $unconfigured = New-DetailRelationship -RelationshipId 'rel-2' -GovernedTenantId '00000000-0000-0000-0000-0000000000c3' -GovernedTenantName 'Externer Tenant' -MemberName '' -MemberTenantFqdn '' -ConfigurationState 'Nicht konfiguriert' -TemplateId 'tpl-2' -TemplateName 'LAB-DirectoryReaders'
            $result = [pscustomobject]@{ Output = @($configured, $unconfigured) }
            $context = [pscustomobject]@{
                GoverningTenantFqdn = 'master.example.com'
                Member              = @([pscustomobject]@{ MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantId = '00000000-0000-0000-0000-0000000000b2' })
                RelationshipStatus  = 'Active'
                Scope               = 'AllInMaster'
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen anzeigen' -Selection '3' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'GOVERNANCE-BEZIEHUNGEN'
            $joined | Should -Match 'Umfang: Alle Beziehungen im Master \| Filter: Aktiv'
            $joined | Should -Match 'NICHT KONFIGURIERTE TENANTS'
            $joined | Should -Match 'Externer Tenant'
            $joined | Should -Match 'rel-1'
            $joined | Should -Match 'rel-2'
            (Get-CounterItem $lines) | Should -Contain 'Beziehungen: 2'
            (Get-CounterItem $lines) | Should -Contain 'Konfiguriert: 1'
            (Get-CounterItem $lines) | Should -Contain 'Nicht konfiguriert: 1'
        }

        It 'reports ambiguous members from the retained result without assigning them' {
            $ambiguous = New-DetailRelationship -RelationshipId 'rel-3' -ConfigurationState 'Mehrdeutig'
            $result = [pscustomobject]@{ Output = @($ambiguous) }
            $context = [pscustomobject]@{
                GoverningTenantFqdn = 'master.example.com'
                Member              = @()
                RelationshipStatus  = 'Active'
                Scope               = 'AllInMaster'
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen anzeigen' -Selection '3' -Result $result -Context $context -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'MEHRDEUTIGE KONFIGURATION'
            $joined | Should -Match 'Grund: Der Member ist in der Konfiguration mehrdeutig definiert\.'
            (Get-CounterItem $lines) | Should -Contain 'Mehrdeutig: 1'
        }

        It 'shows a clear notice when the retained relationship inventory is empty' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen anzeigen' -Selection '3' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'Keine Governance-Beziehungen entsprechen dem ausgewählten Filter.'
        }
    }
}
Describe 'Interactive Ausgabedetails for maintenance operations (task 3)' {
    BeforeAll {
        function Get-DetailLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }
    }

    Context 'option 4 comparison details' {
        BeforeAll {
            function New-ComparisonRequest {
                param(
                    [string] $Id = 'req-1',
                    [string] $Status = 'accepted',
                    [string] $PolicyId = 'tpl-1'
                )

                return [pscustomobject]@{
                    Id                    = $Id
                    RequestId             = $Id
                    PolicyId              = $PolicyId
                    PolicyTemplateId      = $PolicyId
                    Status                = $Status
                    RequestStatus         = $Status
                    ExpirationUtc         = [DateTime]::UtcNow.AddDays(1)
                }
            }

            function New-ComparisonAssessment {
                param(
                    [string] $TemplateId = 'tpl-1',
                    [string] $TemplateDisplayName = 'Bnk-Tier0-01',
                    [object] $DesiredTemplateVersion = 4,
                    [string] $RelationshipState = 'Current',
                    [string] $RequestState = 'None',
                    [object[]] $RelationshipIds = @('rel-1'),
                    [object[]] $RequestIds = @(),
                    [object[]] $Requests = @(),
                    [object[]] $PendingRequestIds = @(),
                    [object] $CurrentRelationshipVersion = 4,
                    [bool] $DuplicateActiveRelationships = $false,
                    [bool] $TemplateEmpty = $false,
                    [string] $ClassificationReason = '',
                    [object[]] $Diagnostics = @()
                )

                return [pscustomobject]@{
                    MemberName                   = 'Member 1'
                    MemberTenantFqdn             = 'member1.example.com'
                    MemberTenantId               = '00000000-0000-0000-0000-0000000000b2'
                    TemplateId                   = $TemplateId
                    TemplateDisplayName          = $TemplateDisplayName
                    DesiredTemplateVersion       = $DesiredTemplateVersion
                    RelationshipState            = $RelationshipState
                    RequestState                 = $RequestState
                    RelationshipIds              = $RelationshipIds
                    ActiveRelationshipCount      = @($RelationshipIds).Count
                    SelectedRelationshipId       = if (@($RelationshipIds).Count -gt 0) { $RelationshipIds[0] } else { '' }
                    CurrentRelationshipVersion   = $CurrentRelationshipVersion
                    RequestIds                   = $RequestIds
                    PendingRequestIds            = $PendingRequestIds
                    PendingRequestCount          = @($PendingRequestIds).Count
                    DuplicateActiveRelationships = $DuplicateActiveRelationships
                    DuplicatePendingRequests     = $RequestState -eq 'DuplicatePending'
                    AssignmentDataAvailable      = $true
                    TemplateDataAvailable        = $true
                    TemplateEmpty                = $TemplateEmpty
                    ActionRequired               = $RelationshipState -in @('Missing', 'Stale', 'Empty', 'DataUnavailable')
                    ClassificationReason         = $ClassificationReason
                    Diagnostics                  = $Diagnostics
                    Template                     = $null
                    Relationships                = @()
                    Requests                     = $Requests
                }
            }

            function New-ComparisonMember {
                param(
                    [string] $MemberName = 'Member 1',
                    [string] $MemberTenantFqdn = 'member1.example.com',
                    [string] $AssessmentState = 'Maintenance',
                    [object[]] $Assessments = @(),
                    [object] $Counts = $null,
                    [string] $AssessmentReason = '',
                    [string] $Error = '',
                    [object[]] $Diagnostics = @(),
                    [object[]] $PendingRequestIds = @()
                )

                if ($null -eq $Counts) {
                    $Counts = Get-GovernanceComparisonCounts -Assessment $Assessments
                }

                return [pscustomobject]@{
                    Member              = $MemberTenantFqdn
                    MemberTenantId      = '00000000-0000-0000-0000-0000000000b2'
                    MemberName          = $MemberName
                    MemberTenantFqdn    = $MemberTenantFqdn
                    AssessmentState     = $AssessmentState
                    AssessmentReason    = $AssessmentReason
                    MaintenanceEligible = $AssessmentState -eq 'Maintenance'
                    Counts              = $Counts
                    Assessments         = $Assessments
                    PendingRequestIds   = $PendingRequestIds
                    Error               = $Error
                    Diagnostics         = $Diagnostics
                }
            }

            function Get-ComparisonDetailLines {
                param([object[]] $Member)

                $result = [pscustomobject]@{ Output = @($Member) }
                $ui = New-FakeHostUi -Answers @('D', 'H')
                $captured = @(
                    Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen vergleichen' -Selection '4' -Result $result -HostUi $ui *>&1
                )

                return @(Get-DetailLine -Output $captured)
            }
        }

        It 'renders a current-only member with its existing state and relationship IDs' {
            $assessment = New-ComparisonAssessment -ClassificationReason 'Mindestens eine aktive Beziehung verwendet Version 4.'
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Member 1 \| member1\.example\.com'
            $joined | Should -Match 'Current: 1 \| Missing: 0 \| Stale: 0'
            $lines | Should -Contain 'AKTUELLE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v4 \| Current'
            $joined | Should -Match 'Beziehung-ID: rel-1'
            $joined | Should -Not -Match 'TEMPLATE-BEWERTUNGEN'
            $joined | Should -Not -Match 'Request: None'
            $joined | Should -Not -Match 'Grund: Mindestens eine aktive Beziehung verwendet Version 4\.'
        }

        It 'summarizes historical accepted requests instead of listing request IDs' {
            $assessment = New-ComparisonAssessment -RequestIds @('req-1', 'req-2', 'req-3') -Requests @(
                (New-ComparisonRequest -Id 'req-1' -Status 'accepted')
                (New-ComparisonRequest -Id 'req-2' -Status 'accepted')
                (New-ComparisonRequest -Id 'req-3' -Status 'accepted')
            )
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'REQUEST-HISTORIE'
            $joined | Should -Match 'Bnk-Tier0-01 \| Historisch angenommene Requests: 3'
            $joined | Should -Not -Match 'Request-IDs: req-1'
            $joined | Should -Not -Match 'req-2'
            $joined | Should -Not -Match 'req-3'
        }

        It 'omits the request history section when no historical requests exist' {
            $assessment = New-ComparisonAssessment
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))

            $lines | Should -Not -Contain 'REQUEST-HISTORIE'
        }

        It 'counts only accepted requests when request statuses are mixed' {
            $assessment = New-ComparisonAssessment -RequestIds @('req-a', 'req-r', 'req-e') -Requests @(
                (New-ComparisonRequest -Id 'req-a' -Status 'accepted')
                (New-ComparisonRequest -Id 'req-r' -Status 'rejected')
                (New-ComparisonRequest -Id 'req-e' -Status 'expired')
            )
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Bnk-Tier0-01 \| Historisch angenommene Requests: 1'
            $joined | Should -Not -Match 'Historisch angenommene Requests: 3'
        }

        It 'never invents a historical count when the request objects are missing' {
            $assessment = New-ComparisonAssessment -RequestIds @('req-x', 'req-y')
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'REQUEST-HISTORIE'
            $joined | Should -Match 'Bnk-Tier0-01 \| Request-Historie nicht eindeutig klassifizierbar'
            $joined | Should -Not -Match 'Historisch angenommene Requests'
        }

        It 'shows one concise note when historical correlation is ambiguous' {
            $assessment = New-ComparisonAssessment -RequestIds @('req-1') -Requests @(
                (New-ComparisonRequest -Id 'req-1' -Status 'accepted')
            )
            $assessment | Add-Member -NotePropertyName 'LifecycleCorrelation' -NotePropertyValue 'CorrelationAmbiguous'
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Hinweis: Historische Request-Zuordnungen sind nicht vollständig eindeutig\.'
            $joined | Should -Match 'Dies beeinflusst die Bewertung aktueller Pending Requests nicht\.'
            ([regex]::Matches($joined, 'nicht vollständig eindeutig')).Count | Should -Be 1
        }

        It 'renders a stale relationship with its version transition and stable IDs' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Stale' -CurrentRelationshipVersion 2 -DesiredTemplateVersion 3 -ClassificationReason "Die aktive Beziehung verwendet Version '2', das aktuelle Template Version '3'."
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'VERALTETE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v2 (?:->|\u2192) v3 \| Stale'
            $joined | Should -Match 'Beziehung-ID: rel-1'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Not -Match 'Grund: Die aktive Beziehung verwendet Version'
        }

        It 'renders a missing relationship with its template ID' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Missing' -RelationshipIds @() -CurrentRelationshipVersion $null -ClassificationReason 'Für das Template fehlt eine aktive Governance-Beziehung.'
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'FEHLENDE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v4 \| Missing'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Not -Match 'Beziehung-ID:'
        }

        It 'renders a valid pending request with its request ID and status' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Missing' -RelationshipIds @() -CurrentRelationshipVersion $null -RequestState 'Pending' -PendingRequestIds @('req-pending-1') -RequestIds @('req-pending-1') -Requests @(
                (New-ComparisonRequest -Id 'req-pending-1' -Status 'pending')
            )
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AUSSTEHENDE REQUESTS'
            $joined | Should -Match 'Bnk-Tier0-01 \| v4'
            $joined | Should -Match 'Request-ID: req-pending-1'
            $joined | Should -Match 'Status: Pending'
            $joined | Should -Not -Match 'Historisch angenommene Requests'
        }

        It 'renders duplicate pending requests with their duplicate status' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Missing' -RelationshipIds @() -CurrentRelationshipVersion $null -RequestState 'DuplicatePending' -PendingRequestIds @('req-d1', 'req-d2') -RequestIds @('req-d1', 'req-d2') -Requests @(
                (New-ComparisonRequest -Id 'req-d1' -Status 'pending')
                (New-ComparisonRequest -Id 'req-d2' -Status 'pending')
            )
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AUSSTEHENDE REQUESTS'
            $joined | Should -Match 'Request-ID: req-d1, req-d2'
            $joined | Should -Match 'Status: DuplicatePending'
            (Get-CounterItem $lines) | Should -Contain 'Doppelte Requests: 1'
        }

        It 'keeps an unknown request status visible with its diagnostics' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Missing' -RelationshipIds @() -CurrentRelationshipVersion $null -RequestState 'Unknown' -Diagnostics @('Unbekannter Governance-Request-Status bei Request req-unknown.')
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'UNKLARER REQUESTSTATUS'
            $joined | Should -Match 'Bnk-Tier0-01 \| Unknown'
            $joined | Should -Match 'Diagnose: Unbekannter Governance-Request-Status bei Request req-unknown\.'
            (Get-CounterItem $lines) | Should -Contain 'Unklarer Requeststatus: 1'
        }

        It 'keeps Orphan, Empty and OtherGroup findings visible with their reasons' {
            $orphan = New-ComparisonAssessment -TemplateId 'tpl-orphan' -TemplateDisplayName 'Bnk-Tier4-01' -RelationshipState 'Orphan' -RelationshipIds @('rel-orphan') -ClassificationReason "Die aktive Beziehung verweist auf die unbekannte Template-ID 'tpl-orphan'."
            $empty = New-ComparisonAssessment -TemplateId 'tpl-empty' -TemplateDisplayName 'Bnk-Tier5-01' -RelationshipState 'Empty' -RelationshipIds @('rel-empty') -ClassificationReason 'Das zugehörige aktive Template besitzt weder Rollen- noch Anwendungszuweisungen.'
            $otherGroup = New-ComparisonAssessment -TemplateId 'tpl-other' -TemplateDisplayName 'Atr-Tier1-01' -RelationshipState 'OtherGroup' -RelationshipIds @('rel-other') -ClassificationReason "Die aktive Beziehung verweist auf das bekannte Template 'tpl-other' außerhalb der Tenant-Gruppe."
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($orphan, $empty, $otherGroup)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'VERWAISTE BEZIEHUNGEN'
            $lines | Should -Contain 'LEERE BEZIEHUNGEN'
            $lines | Should -Contain 'ANDERE TENANT-GRUPPE'
            $joined | Should -Match 'Bnk-Tier4-01 \| Orphan'
            $joined | Should -Match 'Template-ID: tpl-orphan'
            $joined | Should -Match 'Beziehungs-IDs: rel-orphan'
            $joined | Should -Match 'Bnk-Tier5-01 \| Empty'
            $joined | Should -Match 'Atr-Tier1-01 \| OtherGroup'
            $joined | Should -Match 'Grund: Das zugehörige aktive Template besitzt weder Rollen- noch Anwendungszuweisungen\.'
            (Get-CounterItem $lines) | Should -Contain 'Orphan: 1'
            (Get-CounterItem $lines) | Should -Contain 'Empty: 1'
            (Get-CounterItem $lines) | Should -Contain 'OtherGroup: 1'
        }

        It 'keeps duplicate active relationships visible with their stable IDs' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Stale' -RelationshipIds @('rel-dup-1', 'rel-dup-2') -CurrentRelationshipVersion 1 -DesiredTemplateVersion 2 -DuplicateActiveRelationships $true -ClassificationReason "Die aktive Beziehung verwendet Version '1', das aktuelle Template Version '2'."
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'DOPPELTE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| Doppelte aktive Beziehungen'
            $joined | Should -Match 'Beziehungs-IDs: rel-dup-1, rel-dup-2'
            (Get-CounterItem $lines) | Should -Contain 'Doppelte Beziehungen: 1'
        }

        It 'keeps unavailable assignment data visible with its reason' {
            $assessment = New-ComparisonAssessment -RelationshipState 'DataUnavailable' -DesiredTemplateVersion $null -CurrentRelationshipVersion $null -ClassificationReason 'Beziehungs- oder Template-Zuweisungsdaten sind für eine verlässliche Bewertung nicht vollständig verfügbar.'
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'DATEN NICHT VERFÜGBAR'
            $joined | Should -Match 'Bnk-Tier0-01 \| DataUnavailable'
            $joined | Should -Match 'Grund: Beziehungs- oder Template-Zuweisungsdaten sind für eine verlässliche Bewertung nicht vollständig verfügbar\.'
            (Get-CounterItem $lines) | Should -Contain 'Daten nicht verfügbar: 1'
        }

        It 'keeps failed assessments and their diagnostics visible' {
            $lines = @(
                Get-ComparisonDetailLines -Member (New-ComparisonMember -AssessmentState 'Failed' -AssessmentReason 'Member konnte nicht gelesen werden.' -Error 'Member sign-in failed' -Diagnostics @('Tenant member1.example.com nicht erreichbar.'))
            )
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Status: Failed'
            $joined | Should -Match 'Bewertungsgrund: Member konnte nicht gelesen werden\.'
            $joined | Should -Match 'Fehler: Member sign-in failed'
            $joined | Should -Match 'Diagnose: Tenant member1\.example\.com nicht erreichbar\.'
        }

        It 'keeps onboarding required and pending visible with their reasons' {
            $required = New-ComparisonMember -AssessmentState 'InitialOnboardingRequired' -AssessmentReason 'Keine aktive Governance-Beziehung und kein passender initial ausstehender Request.'
            $pending = New-ComparisonMember -MemberName 'Member 2' -MemberTenantFqdn 'member2.example.com' -AssessmentState 'PendingOnboarding' -AssessmentReason 'Keine aktive Beziehung; 1 ausstehende initiale Request(s) für die konfigurierte Tenant-Gruppe.' -PendingRequestIds @('req-onboarding-1')
            $lines = @(Get-ComparisonDetailLines -Member @($required, $pending))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Status: InitialOnboardingRequired'
            $joined | Should -Match 'Status: PendingOnboarding'
            $joined | Should -Match 'Bewertungsgrund: Keine aktive Governance-Beziehung und kein passender initial ausstehender Request\.'
            $joined | Should -Match 'Request-ID: req-onboarding-1'
            $joined | Should -Match 'Status: Pending'
        }

        It 'renders multiple members in configuration order with one identity line each' {
            $memberA = New-ComparisonMember -MemberName 'Member001' -MemberTenantFqdn 'member001.onmicrosoft.com' -Assessments @(
                (New-ComparisonAssessment -TemplateId 'tpl-a' -TemplateDisplayName 'Bnk-Tier0-01' -RelationshipIds @('rel-a-1'))
            )
            $memberB = New-ComparisonMember -MemberName 'Member002' -MemberTenantFqdn 'member002.onmicrosoft.com' -Assessments @(
                (New-ComparisonAssessment -TemplateId 'tpl-b' -TemplateDisplayName 'Bnk-Tier1-01' -RelationshipState 'Stale' -RelationshipIds @('rel-b-1') -CurrentRelationshipVersion 2 -DesiredTemplateVersion 3)
            )
            $lines = @(Get-ComparisonDetailLines -Member @($memberA, $memberB))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Member001 \| member001\.onmicrosoft\.com'
            $joined | Should -Match 'Member002 \| member002\.onmicrosoft\.com'
            ([regex]::Matches($joined, 'Member001 \| member001\.onmicrosoft\.com')).Count | Should -Be 1
            ([regex]::Matches($joined, 'Member002 \| member002\.onmicrosoft\.com')).Count | Should -Be 1
            $joined.IndexOf('Member001') | Should -BeLessThan $joined.IndexOf('Member002')
        }

        It 'suppresses zero-only counters and empty sections' {
            $assessment = New-ComparisonAssessment
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Not -Match 'PendingRequest: 0'
            $joined | Should -Not -Match 'Orphan: 0'
            $joined | Should -Not -Match 'Empty: 0'
            $joined | Should -Not -Match 'OtherGroup: 0'
            $joined | Should -Not -Match 'Doppelte Beziehungen: 0'
            $joined | Should -Not -Match 'Doppelte Requests: 0'
            $joined | Should -Not -Match 'Unklarer Requeststatus: 0'
            $joined | Should -Not -Match 'Daten nicht verfügbar: 0'
            $lines | Should -Not -Contain 'VERALTETE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'FEHLENDE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'AUSSTEHENDE REQUESTS'
            $lines | Should -Not -Contain 'VERWAISTE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'LEERE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'ANDERE TENANT-GRUPPE'
            $lines | Should -Not -Contain 'DOPPELTE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'UNKLARER REQUESTSTATUS'
            $lines | Should -Not -Contain 'DATEN NICHT VERFÜGBAR'
            $lines | Should -Not -Contain 'WEITERE HINWEISE'
        }

        It 'shows a clear notice when the retained comparison result is empty' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen vergleichen' -Selection '4' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'Keine Vergleichsergebnisse vorhanden.'
        }

        It 'preserves stable identifiers and never dumps raw objects' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Stale' -RelationshipIds @('rel-stable') -CurrentRelationshipVersion 2 -DesiredTemplateVersion 3
            $assessment | Add-Member -NotePropertyName 'OriginalObject' -NotePropertyValue ([pscustomobject]@{ id = 'raw-relationship-object' })
            $lines = @(Get-ComparisonDetailLines -Member (New-ComparisonMember -Assessments @($assessment)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Beziehung-ID: rel-stable'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Not -Match 'raw-relationship-object'
            $joined | Should -Not -Match 'OriginalObject'
        }

        It 'keeps the structured result objects unchanged' {
            $assessment = New-ComparisonAssessment -RelationshipState 'Stale' -RelationshipIds @('rel-1') -CurrentRelationshipVersion 2 -DesiredTemplateVersion 3 -RequestIds @('req-1') -Requests @(
                (New-ComparisonRequest -Id 'req-1' -Status 'accepted')
            )
            $member = New-ComparisonMember -Assessments @($assessment)
            $before = $member | ConvertTo-Json -Depth 8 -Compress

            $null = @(Get-ComparisonDetailLines -Member $member)

            ($member | ConvertTo-Json -Depth 8 -Compress) | Should -Be $before
        }

        It 'keeps the [D], [Z] and [H] navigation of the completion block unchanged' {
            $assessment = New-ComparisonAssessment
            $result = [pscustomobject]@{ Output = @((New-ComparisonMember -Assessments @($assessment))) }
            $ui = New-FakeHostUi -Answers @('D', 'Z', 'D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen vergleichen' -Selection '4' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match '\[D\] Ausgabedetails'
            $joined | Should -Match '\[H\] Hauptmenü'
            $ui.ReadCount | Should -Be 4
        }
    }

    Context 'option 5 update details' {
        BeforeAll {
            function New-UpdateDetailItem {
                param(
                    [string] $TemplateId = 'tpl-1',
                    [string] $TemplateDisplayName = 'Bnk-Tier0-01',
                    [object] $DesiredVersion = 4,
                    [string] $State = 'Current',
                    [string] $Action = 'NoUpdate',
                    [string] $InitialRelationshipState = 'Current',
                    [string] $InitialRequestState = 'None',
                    [object[]] $InitialRelationshipIds = @('rel-1'),
                    [object[]] $InitialRelationshipVersions = @(4),
                    [object[]] $InitialRequestIds = @(),
                    [string] $RequestId = '',
                    [string] $AcceptanceStatus = 'NotAttempted',
                    [string] $VerificationStatus = 'NotAttempted',
                    [string] $TransitionType = '',
                    [object[]] $FinalRelationshipIds = @(),
                    [object[]] $FinalRelationshipVersions = @(),
                    [int] $AcceptedRequestCount = 0,
                    [string] $LifecycleCorrelation = 'None',
                    [string] $Reason = '',
                    [string] $Error = '',
                    [object[]] $Diagnostics = @()
                )

                return [pscustomobject]@{
                    UpdateItemId                = "item-$TemplateId"
                    MemberName                  = 'Member 1'
                    MemberTenantFqdn            = 'member1.example.com'
                    MemberTenantId              = '00000000-0000-0000-0000-0000000000b2'
                    TemplateId                  = $TemplateId
                    TemplateDisplayName         = $TemplateDisplayName
                    DesiredVersion              = $DesiredVersion
                    State                       = $State
                    Action                      = $Action
                    InitialRelationshipState    = $InitialRelationshipState
                    InitialRequestState         = $InitialRequestState
                    InitialRelationshipIds      = $InitialRelationshipIds
                    InitialRelationshipVersions = $InitialRelationshipVersions
                    InitialRequestIds           = $InitialRequestIds
                    RequestId                   = $RequestId
                    AcceptanceStatus            = $AcceptanceStatus
                    VerificationStatus          = $VerificationStatus
                    TransitionType              = $TransitionType
                    FinalRelationshipIds        = $FinalRelationshipIds
                    FinalRelationshipVersions   = $FinalRelationshipVersions
                    AcceptedRequestIds          = @()
                    AcceptedRequestCount        = $AcceptedRequestCount
                    PendingRequests             = @()
                    RequestHistoryNotes         = @()
                    LifecycleCorrelation        = $LifecycleCorrelation
                    Reason                      = $Reason
                    Error                       = $Error
                    Diagnostics                 = $Diagnostics
                }
            }

            function New-UpdateDetailMember {
                param(
                    [string] $Status = 'Current',
                    [object[]] $Items = @(),
                    [string] $Error = '',
                    [object[]] $Diagnostics = @()
                )

                return [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = $Status
                    UpdatesRequired       = 0
                    RequestsCreated       = 0
                    RequestsAccepted      = 0
                    RelationshipsVerified = 0
                    RequestsStillPending  = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = $Error
                    Diagnostics           = $Diagnostics
                    Items                 = $Items
                }
            }

            function Get-UpdateDetailLines {
                param([object[]] $Member)

                $result = [pscustomobject]@{ Output = @($Member) }
                $ui = New-FakeHostUi -Answers @('D', 'H')
                $captured = @(
                    Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen aktualisieren' -Selection '5' -Result $result -HostUi $ui *>&1
                )

                return @(Get-DetailLine -Output $captured)
            }
        }

        It 'renders a current-only member without execution or verification fields' {
            $item = New-UpdateDetailItem
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Member 1 \| member1\.example\.com'
            $joined | Should -Match 'Status: Current \| Beziehungen: 1'
            $lines | Should -Contain 'AKTUELLE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v4 \| Current'
            $joined | Should -Match 'Beziehung-ID: rel-1'
            $lines | Should -Contain 'Keine Änderungen ausgeführt.'
            $joined | Should -Not -Match 'Annahme:'
            $joined | Should -Not -Match 'Verifikation:'
            $joined | Should -Not -Match 'Endbeziehung:'
            $joined | Should -Not -Match 'Übergang:'
            $joined | Should -Not -Match 'Updates erforderlich:'
            $joined | Should -Not -Match 'Blockierte Elemente:'
        }

        It 'summarizes historical accepted requests without repeating request IDs' {
            $item = New-UpdateDetailItem -AcceptedRequestCount 8
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'REQUEST-HISTORIE'
            $joined | Should -Match 'Bnk-Tier0-01 \| Historisch angenommene Requests: 8'
            $joined | Should -Not -Match 'Angenommene Request-IDs:'
            $joined | Should -Not -Match 'Ausgangs-Requests:'
            $joined | Should -Not -Match 'Hinweis: Request'
        }

        It 'shows one concise note when historical correlation is ambiguous' {
            $item = New-UpdateDetailItem -AcceptedRequestCount 8 -LifecycleCorrelation 'CorrelationAmbiguous'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Hinweis: Historische Request-Zuordnungen sind nicht vollständig eindeutig\.'
            $joined | Should -Match 'Dies beeinflusst die Bewertung aktueller Pending Requests nicht\.'
            ([regex]::Matches($joined, 'nicht vollständig eindeutig')).Count | Should -Be 1
            $joined | Should -Not -Match 'NICHT VERIFIZIERTE ÄNDERUNGEN'
        }

        It 'renders a verified in-place update with request, relationship and transition evidence' {
            $item = New-UpdateDetailItem -State 'Accepted_Verified' -Action 'Complete' -InitialRelationshipState 'Stale' -InitialRelationshipVersions @(3) -DesiredVersion 4 -RequestId 'req-1' -AcceptanceStatus 'Accepted' -VerificationStatus 'Verified' -TransitionType 'InPlaceUpdated' -FinalRelationshipIds @('rel-1') -FinalRelationshipVersions @(4) -AcceptedRequestCount 1
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Updated' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AKTUALISIERTE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v3 (?:->|\u2192) v4 \| Verifiziert'
            $joined | Should -Match 'Request-ID: req-1'
            $joined | Should -Match 'Beziehung-ID: rel-1'
            $joined | Should -Match 'Übergang: InPlaceUpdated'
            $joined | Should -Not -Match 'Keine Änderungen ausgeführt\.'
        }

        It 'renders a replaced relationship with old and new relationship IDs' {
            $item = New-UpdateDetailItem -State 'Accepted_Verified' -Action 'Complete' -InitialRelationshipState 'Stale' -InitialRelationshipIds @('rel-old') -InitialRelationshipVersions @(2) -DesiredVersion 3 -RequestId 'req-2' -AcceptanceStatus 'Accepted' -VerificationStatus 'Verified' -TransitionType 'ReplacedRelationship' -FinalRelationshipIds @('rel-new') -FinalRelationshipVersions @(3)
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Updated' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AKTUALISIERTE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v2 (?:->|\u2192) v3 \| Verifiziert'
            $joined | Should -Match 'Alte Beziehung: rel-old'
            $joined | Should -Match 'Neue Beziehung: rel-new'
            $joined | Should -Match 'Übergang: ReplacedRelationship'
            $joined | Should -Not -Match 'Beziehung-ID: rel-new'
        }

        It 'renders a newly created relationship in its own section' {
            $item = New-UpdateDetailItem -State 'Accepted_Verified' -Action 'Complete' -InitialRelationshipState 'Missing' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion 1 -RequestId 'req-3' -AcceptanceStatus 'Accepted' -VerificationStatus 'Verified' -TransitionType 'CreatedNewRelationship' -FinalRelationshipIds @('rel-created') -FinalRelationshipVersions @(1)
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Updated' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'NEU ERSTELLTE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'AKTUALISIERTE BEZIEHUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v1 \| Verifiziert'
            $joined | Should -Match 'Request-ID: req-3'
            $joined | Should -Match 'Beziehung-ID: rel-created'
            $joined | Should -Match 'Übergang: CreatedNewRelationship'
        }

        It 'renders a valid pending request with its approval status' {
            $item = New-UpdateDetailItem -State 'Stale_PendingRequest' -Action 'AcceptPendingRequest' -InitialRelationshipState 'Stale' -InitialRequestState 'Pending' -InitialRelationshipVersions @(1) -DesiredVersion 2 -RequestId 'req-pending'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'PendingApproval' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AUSSTEHENDE REQUESTS'
            $joined | Should -Match 'Bnk-Tier0-01 \| v2'
            $joined | Should -Match 'Request-ID: req-pending'
            $joined | Should -Match 'Status: Genehmigung ausstehend'
            $joined | Should -Not -Match 'Keine Änderungen ausgeführt\.'
        }

        It 'keeps a request creation failure visible with its error and diagnostics' {
            $item = New-UpdateDetailItem -State 'RequestCreationFailed' -Action 'NoUpdate' -InitialRelationshipState 'Missing' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion 1 -Reason 'Request-Erstellung fehlgeschlagen.' -Error 'Forbidden' -Diagnostics @('RequestCreationFailed: Forbidden')
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Failed' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'FEHLGESCHLAGENE ELEMENTE'
            $joined | Should -Match 'Bnk-Tier0-01 \| Fehlgeschlagen'
            $joined | Should -Match 'Fehler: Forbidden'
            $joined | Should -Match 'Diagnose: RequestCreationFailed: Forbidden'
            $joined | Should -Match 'Nächster Schritt: Diagnose prüfen und Option \[5\] erneut ausführen\.'
        }

        It 'keeps a request acceptance failure visible' {
            $item = New-UpdateDetailItem -State 'AcceptanceFailed' -Action 'NoUpdate' -InitialRelationshipState 'Missing' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion 1 -RequestId 'req-4' -AcceptanceStatus 'Failed' -Reason 'Member-Authentifizierung oder Annahme fehlgeschlagen.' -Error 'AADSTS65001'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Failed' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'FEHLGESCHLAGENE ELEMENTE'
            $joined | Should -Match 'Request-ID: req-4'
            $joined | Should -Match 'Fehler: AADSTS65001'
        }

        It 'keeps a verification failure visible as a failed element' {
            $item = New-UpdateDetailItem -State 'VerificationFailed' -Action 'ReviewVerification' -InitialRelationshipState 'Stale' -InitialRelationshipVersions @(1) -DesiredVersion 2 -RequestId 'req-5' -AcceptanceStatus 'Accepted' -VerificationStatus 'Failed' -Reason 'Die Master-Verifikation ist technisch fehlgeschlagen.'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Failed' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'FEHLGESCHLAGENE ELEMENTE'
            $joined | Should -Match 'Request-ID: req-5'
            $joined | Should -Match 'Grund: Die Master-Verifikation ist technisch fehlgeschlagen\.'
        }

        It 'keeps an accepted but unverified change visible' {
            $item = New-UpdateDetailItem -State 'Accepted_Unverified' -Action 'ReviewVerification' -InitialRelationshipState 'Stale' -InitialRelationshipVersions @(1) -DesiredVersion 2 -RequestId 'req-6' -AcceptanceStatus 'Accepted' -VerificationStatus 'Unverified' -Reason 'Der angenommene Request wurde nicht eindeutig verifiziert.'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'PendingApproval' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'NICHT VERIFIZIERTE ÄNDERUNGEN'
            $joined | Should -Match 'Bnk-Tier0-01 \| v1 (?:->|\u2192) v2 \| Nicht verifiziert'
            $joined | Should -Match 'Request-ID: req-6'
            $joined | Should -Match 'Grund: Der angenommene Request wurde nicht eindeutig verifiziert\.'
        }

        It 'keeps blocked items, their reason and the next step visible' {
            $item = New-UpdateDetailItem -State 'Blocked' -Action 'ReviewRequest' -InitialRelationshipState 'Missing' -InitialRequestState 'Pending' -InitialRelationshipIds @() -InitialRelationshipVersions @() -Reason 'Ein widersprüchlicher Request liegt vor.'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Blocked' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'BLOCKIERTE ELEMENTE'
            $joined | Should -Match 'Bnk-Tier0-01 \| Blockiert'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Match 'Grund: Ein widersprüchlicher Request liegt vor\.'
            $joined | Should -Match 'Nächster Schritt: Widersprüchlichen oder unklaren Requestzustand klären'
            $joined | Should -Not -Match 'Keine Änderungen ausgeführt\.'
        }

        It 'keeps a skipped item visible in its own section' {
            $item = New-UpdateDetailItem -State 'AcceptanceSkipped' -Action 'NoUpdate' -InitialRelationshipState 'Missing' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion 1 -RequestId 'req-7' -AcceptanceStatus 'Skipped' -Reason 'Der Operator hat die Annahme abgelehnt.'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Skipped' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'ÜBERSPRUNGENE ELEMENTE'
            $joined | Should -Match 'Bnk-Tier0-01 \| Übersprungen'
            $joined | Should -Match 'Request-ID: req-7'
            $joined | Should -Match 'Grund: Der Operator hat die Annahme abgelehnt\.'
        }

        It 'keeps excluded OtherGroup items visible without treating them as blocked' {
            $item = New-UpdateDetailItem -State 'Excluded' -Action 'NoUpdate' -InitialRelationshipState 'OtherGroup' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion 1 -Reason 'Template gehört zu einer anderen Gruppe.'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AUSGESCHLOSSENE ELEMENTE'
            $lines | Should -Not -Contain 'BLOCKIERTE ELEMENTE'
            $joined | Should -Match 'Grund: Template gehört zu einer anderen Gruppe\.'
            $joined | Should -Match 'Hinweis: Ausgeschlossen, kein Fehler\.'
        }

        It 'keeps cleanup and onboarding items visible with their next steps' {
            $cleanupItem = New-UpdateDetailItem -TemplateId 'tpl-2' -TemplateDisplayName 'Bnk-Tier1-01' -State 'CleanupOnly' -InitialRelationshipState 'Orphan' -DesiredVersion 1 -Reason 'Verwaiste Beziehung ohne gültiges Template.'
            $onboardingItem = New-UpdateDetailItem -TemplateId '' -TemplateDisplayName '' -State 'OnboardingOnly' -InitialRelationshipState '' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion $null -Reason 'Onboarding ist noch nicht abgeschlossen.'
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @($cleanupItem, $onboardingItem)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'WEITERE HINWEISE'
            $joined | Should -Match 'Bnk-Tier1-01 \| Nur Bereinigung'
            $joined | Should -Match 'Nächster Schritt: Option \[6\] Remove-GovernanceRelationshipCandidate verwenden\.'
            $joined | Should -Match 'Member-Ebene \| Nur Onboarding'
            $joined | Should -Match 'Nächster Schritt: Option \[1\] Invoke-GovernanceTenantOnboarding verwenden\.'
        }

        It 'renders mixed member outcomes in separate sections without duplication' {
            $currentItem = New-UpdateDetailItem -TemplateId 'tpl-1' -TemplateDisplayName 'Bnk-Tier0-01'
            $updatedItem = New-UpdateDetailItem -TemplateId 'tpl-2' -TemplateDisplayName 'Bnk-Tier1-01' -State 'Accepted_Verified' -Action 'Complete' -InitialRelationshipState 'Stale' -InitialRelationshipIds @('rel-2') -InitialRelationshipVersions @(2) -DesiredVersion 3 -RequestId 'req-2' -AcceptanceStatus 'Accepted' -VerificationStatus 'Verified' -TransitionType 'InPlaceUpdated' -FinalRelationshipIds @('rel-2') -FinalRelationshipVersions @(3)
            $pendingItem = New-UpdateDetailItem -TemplateId 'tpl-3' -TemplateDisplayName 'Bnk-Tier2-01' -State 'Missing_PendingRequest' -Action 'AcceptPendingRequest' -InitialRelationshipState 'Missing' -InitialRelationshipIds @() -InitialRelationshipVersions @() -DesiredVersion 1 -RequestId 'req-3'
            $blockedItem = New-UpdateDetailItem -TemplateId 'tpl-4' -TemplateDisplayName 'Bnk-Tier3-01' -State 'Blocked' -Action 'ReviewRequest' -InitialRelationshipState 'Missing' -InitialRelationshipIds @() -InitialRelationshipVersions @() -Reason 'Der Requestzustand ist nicht lesbar.'
            $lines = @(
                Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'PartiallyUpdated' -Items @(
                        $currentItem, $updatedItem, $pendingItem, $blockedItem
                    ))
            )
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AKTUELLE BEZIEHUNGEN'
            $lines | Should -Contain 'AKTUALISIERTE BEZIEHUNGEN'
            $lines | Should -Contain 'AUSSTEHENDE REQUESTS'
            $lines | Should -Contain 'BLOCKIERTE ELEMENTE'
            $joined | Should -Match 'Status: PartiallyUpdated \| Beziehungen: 4'
            $joined | Should -Not -Match 'Keine Änderungen ausgeführt\.'
            ([regex]::Matches($joined, 'Member 1 \| member1\.example\.com')).Count | Should -Be 1
        }

        It 'omits empty sections and zero-only counters' {
            $item = New-UpdateDetailItem
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Not -Contain 'AKTUALISIERTE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'NEU ERSTELLTE BEZIEHUNGEN'
            $lines | Should -Not -Contain 'AUSSTEHENDE REQUESTS'
            $lines | Should -Not -Contain 'BLOCKIERTE ELEMENTE'
            $lines | Should -Not -Contain 'ÜBERSPRUNGENE ELEMENTE'
            $lines | Should -Not -Contain 'FEHLGESCHLAGENE ELEMENTE'
            $lines | Should -Not -Contain 'NICHT VERIFIZIERTE ÄNDERUNGEN'
            $lines | Should -Not -Contain 'AUSGESCHLOSSENE ELEMENTE'
            $lines | Should -Not -Contain 'WEITERE HINWEISE'
            $joined | Should -Not -Match 'Blockierte Elemente: 0'
            $joined | Should -Not -Match 'Ausgeschlossene Elemente: 0'
            $joined | Should -Not -Match 'Weiterhin ausstehend: 0'
        }

        It 'keeps failed member assessments and their diagnostics visible' {
            $lines = @(
                Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Failed' -Error 'Member konnte nicht gelesen werden.' -Diagnostics @('Tenant member1.example.com nicht erreichbar.'))
            )
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Status: Failed \| Beziehungen: 0'
            $joined | Should -Match 'Fehler: Member konnte nicht gelesen werden\.'
            $joined | Should -Match 'Diagnose: Tenant member1\.example\.com nicht erreichbar\.'
            $joined | Should -Not -Match 'Keine Änderungen ausgeführt\.'
        }

        It 'does not claim a no-action outcome for a member without items' {
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Items @()))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Status: Current \| Beziehungen: 0'
            $joined | Should -Not -Match 'Keine Änderungen ausgeführt\.'
        }

        It 'shows a clear notice when the retained update result is empty' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen aktualisieren' -Selection '5' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'Keine Aktualisierungsergebnisse vorhanden.'
        }

        It 'preserves stable identifiers and never dumps raw objects' {
            $item = New-UpdateDetailItem -State 'Accepted_Verified' -Action 'Complete' -InitialRelationshipState 'Stale' -InitialRelationshipVersions @(3) -DesiredVersion 4 -RequestId 'req-stable' -AcceptanceStatus 'Accepted' -VerificationStatus 'Verified' -TransitionType 'InPlaceUpdated' -FinalRelationshipIds @('rel-stable') -FinalRelationshipVersions @(4)
            $item | Add-Member -MemberType NoteProperty -Name 'OriginalObject' -Value ([pscustomobject]@{ id = 'raw-relationship-object' })
            $lines = @(Get-UpdateDetailLines -Member (New-UpdateDetailMember -Status 'Updated' -Items @($item)))
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'Request-ID: req-stable'
            $joined | Should -Match 'Beziehung-ID: rel-stable'
            $joined | Should -Not -Match 'raw-relationship-object'
            $joined | Should -Not -Match 'OriginalObject'
        }

        It 'keeps the structured result objects unchanged' {
            $item = New-UpdateDetailItem -State 'Accepted_Verified' -Action 'Complete' -InitialRelationshipState 'Stale' -InitialRelationshipVersions @(3) -DesiredVersion 4 -RequestId 'req-1' -AcceptanceStatus 'Accepted' -VerificationStatus 'Verified' -TransitionType 'InPlaceUpdated' -FinalRelationshipIds @('rel-1') -FinalRelationshipVersions @(4) -AcceptedRequestCount 2
            $member = New-UpdateDetailMember -Status 'Updated' -Items @($item)
            $before = $member | ConvertTo-Json -Depth 8 -Compress

            $null = @(Get-UpdateDetailLines -Member $member)

            ($member | ConvertTo-Json -Depth 8 -Compress) | Should -Be $before
        }

        It 'keeps the [D], [Z] and [H] navigation of the completion block unchanged' {
            $item = New-UpdateDetailItem
            $result = [pscustomobject]@{ Output = @((New-UpdateDetailMember -Items @($item))) }
            $ui = New-FakeHostUi -Answers @('D', 'Z', 'D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen aktualisieren' -Selection '5' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match '\[D\] Ausgabedetails'
            $joined | Should -Match '\[H\] Hauptmenü'
            $ui.ReadCount | Should -Be 4
        }
    }

    Context 'option 6 cleanup details' {
        It 'renders candidate identity, confirmation, termination and verification evidence' {
            $item = [pscustomobject]@{
                CleanupItemId              = 'cleanup-1'
                MemberName                 = 'Member 1'
                MemberTenantFqdn           = 'member1.example.com'
                RelationshipId             = 'rel-1'
                RelationshipState          = 'Orphan'
                Category                   = 'Candidate'
                CandidateType              = 'Orphan'
                PolicyTemplateId           = 'tpl-1'
                PolicyTemplateVersion      = 3
                TemplateDisplayName        = 'Bnk-Tier0-01'
                InitialRelationshipStatus  = 'active'
                ConfirmationDecision       = 'Confirmed'
                RevalidationStatus         = 'Unchanged'
                TerminationRequestStatus   = 'Accepted'
                VerificationStatus         = 'Verified'
                FinalRelationshipStatus    = 'terminated'
                Outcome                    = 'TerminatedVerified'
                OutcomeReason              = 'Beendigung verifiziert.'
                PatchClientRequestId       = 'client-1'
                PatchRequestId             = 'request-1'
                Error                      = ''
                Diagnostics                = @()
            }
            $result = [pscustomobject]@{
                Output = @(
                    [pscustomobject]@{
                        MemberName       = 'Member 1'
                        MemberTenantFqdn = 'member1.example.com'
                        Status           = 'Terminated'
                        CandidatesFound  = 1
                        CandidatesTerminated = 1
                        CandidatesVerified = 1
                        CandidatesAcceptedUnverified = 0
                        CandidatesOutcomeUnknown = 0
                        BlockedItems     = 0
                        ExcludedItems    = 0
                        Error            = ''
                        Items            = @($item)
                    }
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Bereinigungskandidaten beenden' -Selection '6' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match '\[1\] Member 1 \| member1\.example\.com \| Terminated'
            (Get-CounterItem $lines) | Should -Contain 'Kandidaten gefunden: 1'
            (Get-CounterItem $lines) | Should -Contain 'Verifiziert: 1'
            $joined | Should -Match 'Orphan \| v3 \| Candidate \| TerminatedVerified'
            $joined | Should -Match 'Beziehung-ID: rel-1'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Match 'Bestätigung: Confirmed'
            $joined | Should -Match 'Revalidierung: Unchanged'
            $joined | Should -Match 'Beendigungsanforderung: Accepted'
            $joined | Should -Match 'Endverifikation: Verified'
            $joined | Should -Match 'Endstatus: terminated'
            $joined | Should -Match 'Grund: Beendigung verifiziert\.'
            $joined | Should -Match 'client-request-id: client-1'
            $joined | Should -Match 'request-id: request-1'
        }

        It 'never presents an unverified termination as verified' {
            $item = [pscustomobject]@{
                CleanupItemId         = 'cleanup-1'
                MemberName            = 'Member 1'
                MemberTenantFqdn      = 'member1.example.com'
                RelationshipId        = 'rel-1'
                Category              = 'Candidate'
                CandidateType         = 'Orphan'
                PolicyTemplateId      = 'tpl-1'
                PolicyTemplateVersion = 3
                Outcome               = 'TerminationAcceptedUnverified'
                OutcomeReason         = 'Beendigung angenommen, aber nicht verifiziert.'
                VerificationStatus    = 'Unverified'
                FinalRelationshipStatus = 'active'
                Error                 = ''
                Diagnostics           = @()
            }
            $result = [pscustomobject]@{
                Output = @(
                    [pscustomobject]@{
                        MemberName                   = 'Member 1'
                        MemberTenantFqdn             = 'member1.example.com'
                        Status                       = 'PartiallyTerminated'
                        CandidatesFound              = 1
                        CandidatesTerminated         = 1
                        CandidatesVerified           = 0
                        CandidatesAcceptedUnverified = 1
                        CandidatesOutcomeUnknown     = 0
                        BlockedItems                 = 0
                        ExcludedItems                = 0
                        Error                        = ''
                        Items                        = @($item)
                    }
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Bereinigungskandidaten beenden' -Selection '6' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            (Get-CounterItem $lines) | Should -Contain 'Verifiziert: 0'
            (Get-CounterItem $lines) | Should -Contain 'Unverifiziert: 1'
            $joined | Should -Match 'Endverifikation: Unverified'
            $joined | Should -Match 'Endstatus: active'
        }

        It 'keeps blocked candidates and their reason visible' {
            $item = [pscustomobject]@{
                CleanupItemId         = 'cleanup-1'
                MemberName            = 'Member 1'
                MemberTenantFqdn      = 'member1.example.com'
                RelationshipId        = 'rel-1'
                Category              = 'Blocked'
                CandidateType         = 'Empty'
                PolicyTemplateId      = 'tpl-1'
                PolicyTemplateVersion = 3
                Outcome               = 'Blocked'
                BlockReasonCode       = 'StateChanged'
                EligibilityReason     = 'Der Beziehungsstatus hat sich geändert.'
                Error                 = ''
                Diagnostics           = @()
            }
            $result = [pscustomobject]@{
                Output = @(
                    [pscustomobject]@{
                        MemberName       = 'Member 1'
                        MemberTenantFqdn = 'member1.example.com'
                        Status           = 'Blocked'
                        CandidatesFound  = 1
                        CandidatesTerminated = 0
                        CandidatesVerified = 0
                        CandidatesAcceptedUnverified = 0
                        CandidatesOutcomeUnknown = 0
                        BlockedItems     = 1
                        ExcludedItems    = 0
                        Error            = ''
                        Items            = @($item)
                    }
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Bereinigungskandidaten beenden' -Selection '6' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            (Get-CounterItem $lines) | Should -Contain 'Blockiert: 1'
            $joined | Should -Match 'Empty \| v3 \| Blocked \| Blocked'
            $joined | Should -Match 'Grund: Der Beziehungsstatus hat sich geändert\.'
        }

        It 'shows a clear notice when the retained cleanup result is empty' {
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Bereinigungskandidaten beenden' -Selection '6' -Result ([pscustomobject]@{ Output = @() }) -HostUi $ui *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'Keine Bereinigungsergebnisse vorhanden.'
        }
    }
}
Describe 'Interactive Ausgabedetails wiring and regression (task 3)' {
    BeforeAll {
        function Get-DetailLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }
    }

    Context 'launcher wiring' {
        It 'passes selection, retained result and detail context only for the visible operations 1 to 6' {
            $launcherText = [System.IO.File]::ReadAllText($script:LauncherPath)

            $launcherText | Should -Match '\$completionParameters\.Selection = \[string\] \$choice'
            $launcherText | Should -Match '\$completionParameters\.Result = \$outcome'
            $launcherText | Should -Match '\$completionParameters\.Context = Get-SafeProperty -InputObject \$outcome -Name ''DetailContext'''
            $launcherText | Should -Match "\`$choice -in @\('1', '2', '3', '4', '5', '6'\)"
        }

        It 'keeps the completion block free of Graph, authentication and PIM calls' {
            $consoleText = [System.IO.File]::ReadAllText((Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1'))
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($consoleText, [ref] $null, [ref] $null)
            $functions = @(
                'Show-GovernanceOperationCompletion',
                'Show-GovernanceOperationDetails',
                'Write-GovernanceOnboardingDetails',
                'Write-GovernanceTemplateInventoryDetails',
                'Write-GovernanceRelationshipInventoryDetails',
                'Write-GovernanceComparisonDetails',
                'Write-GovernanceMaintenanceUpdateDetails',
                'Write-GovernanceRelationshipCleanupDetails'
            )

            foreach ($name in $functions) {
                $definition = $ast.FindAll({
                        param($node)

                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $node.Name -eq $name
                    }, $true)

                $definition.Count | Should -Be 1 -Because "$name must exist exactly once"
                $body = $definition[0].Extent.Text

                $body | Should -Not -Match 'Invoke-MgGraphRequest' -Because "$name must not call Graph"
                $body | Should -Not -Match 'Invoke-AzureApiRequest' -Because "$name must not call Graph"
                $body | Should -Not -Match 'Connect-AzureApiEngine' -Because "$name must not authenticate"
                $body | Should -Not -Match 'Invoke-GovernanceToolkitScript' -Because "$name must not rerun a focused script"
                $body | Should -Not -Match 'Invoke-GovernancePim' -Because "$name must not activate PIM"
                $body | Should -Not -Match 'New-GovernanceDiagnosticRecord' -Because "$name must not build error diagnostics"
            }
        }

        It 'keeps the technical diagnostic path untouched' {
            $consoleText = [System.IO.File]::ReadAllText((Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1'))

            $consoleText | Should -Match 'function Write-GovernanceTrace'
            $consoleText | Should -Match 'function Write-GovernanceDiagnosticDetails'
            $consoleText | Should -Match 'function Invoke-GovernanceErrorDecision'
            $consoleText | Should -Match '\$script:DiagnosticOutput'
        }

        It 'keeps the operational detail gate closed outside the details view' {
            $consoleText = [System.IO.File]::ReadAllText((Join-Path -Path $script:ToolkitRoot -ChildPath 'Console.ps1'))

            $consoleText | Should -Match '\$script:OperationalDetailOutput = \$false'
            $consoleText | Should -Match '\(-not \$OperationalDetail -or \$script:OperationalDetailOutput\)'
        }
    }

    Context 'regression of the existing operations' {
        It 'keeps the option 2 compact inventory unchanged in normal mode' {
            $template = [pscustomobject]@{
                Id                                     = 'tpl-1'
                DisplayName                            = 'Bnk-Tier0-01'
                Version                                = 4
                TemplateManagementState                = 'ManagedTemplate'
                RoleAssignmentsAvailable               = $true
                ApplicationAssignmentsAvailable        = $true
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision     = @()
            }
            $captured = @(
                Write-GovernanceTemplateList -GoverningTenantFqdn 'master.example.com' -Template @($template) -Scope 'All' *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'TEMPLATE-INVENTAR'
            (Get-CounterItem $lines) | Should -Contain 'Templates: 1'
            $lines | Should -Contain 'Bnk-Tier0-01 | v4 | Rollen: 0 | Apps: 0'
            $lines | Should -Not -Contain 'Template-ID: tpl-1'
        }

        It 'keeps the option 5 concise no-action result unchanged' {
            $results = @(
                [pscustomobject]@{
                    MemberName            = 'Member 1'
                    MemberTenantFqdn      = 'member1.example.com'
                    MemberTenantId        = '00000000-0000-0000-0000-0000000000b2'
                    Status                = 'Current'
                    UpdatesRequired       = 0
                    RequestsStillPending  = 0
                    RelationshipsVerified = 0
                    BlockedItems          = 0
                    ExcludedItems         = 0
                    Error                 = ''
                    Items                 = @([pscustomobject]@{ State = 'Current' })
                }
            )
            $captured = @(Write-GovernanceMaintenanceUpdateSummary -Result $results *>&1)
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'AKTUALISIERUNGSERGEBNIS'
            (Get-CounterItem $lines) | Should -Contain 'Member geprüft: 1'
            $lines | Should -Contain 'Keine Änderungen erforderlich.'
        }

        It 'keeps the option 3 inventory renderer unchanged outside the details view' {
            $relationship = [pscustomobject]@{
                RelationshipId            = 'rel-1'
                Status                    = 'active'
                DisplayName               = 'Bnk-Tier0-01'
                GoverningTenantId         = '00000000-0000-0000-0000-0000000000a1'
                GovernedTenantId          = '00000000-0000-0000-0000-0000000000b2'
                GovernedTenantName        = 'Member 1'
                MemberName                = 'Member 1'
                MemberTenantFqdn          = 'member1.example.com'
                MemberOrder               = 1
                PolicyTemplateId          = 'tpl-1'
                PolicyTemplateDisplayName = 'Bnk-Tier0-01'
                PolicyTemplateVersion     = 4
                CreatedDateTime           = [DateTime]::UtcNow
                RelationshipType          = 'governance'
                CreatedType               = 'default'
                DelegatedRoleSnapshot     = @()
                ApplicationSnapshot       = @()
                MemberConfigurationState  = 'Konfiguriert'
                TemplateManagementState   = 'ManagedTemplate'
                TemplateExists            = $true
                IsSystemRelationship      = $false
                OriginalObject            = [pscustomobject]@{ id = 'rel-1' }
            }
            $captured = @(
                Write-GovernanceRelationshipInventory -Member @([pscustomobject]@{ MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantId = '00000000-0000-0000-0000-0000000000b2' }) -Relationship @($relationship) -Scope 'AllInMaster' *>&1
            )
            $lines = @(Get-DetailLine -Output $captured)

            $lines | Should -Contain 'GOVERNANCE-BEZIEHUNGEN'
            $lines | Should -Not -Contain 'Template-ID: tpl-1'
            $lines | Should -Not -Contain 'Governed-Tenant-ID: 00000000-0000-0000-0000-0000000000b2'
        }

        It 'keeps the operational detail lines hidden in the normal option 3 view' {
            $relationship = [pscustomobject]@{
                RelationshipId            = 'rel-1'
                Status                    = 'active'
                DisplayName               = 'Bnk-Tier0-01'
                GoverningTenantId         = '00000000-0000-0000-0000-0000000000a1'
                GovernedTenantId          = '00000000-0000-0000-0000-0000000000b2'
                GovernedTenantName        = 'Member 1'
                MemberName                = 'Member 1'
                MemberTenantFqdn          = 'member1.example.com'
                MemberOrder               = 1
                PolicyTemplateId          = 'tpl-1'
                PolicyTemplateDisplayName = 'Bnk-Tier0-01'
                PolicyTemplateVersion     = 4
                CreatedDateTime           = [DateTime]::UtcNow
                RelationshipType          = 'governance'
                CreatedType               = 'default'
                DelegatedRoleSnapshot     = @()
                ApplicationSnapshot       = @()
                MemberConfigurationState  = 'Konfiguriert'
                TemplateManagementState   = 'ManagedTemplate'
                TemplateExists            = $true
                IsSystemRelationship      = $false
                OriginalObject            = [pscustomobject]@{ id = 'rel-1' }
            }
            $captured = @(
                Write-GovernanceRelationshipInventory -Member @([pscustomobject]@{ MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantId = '00000000-0000-0000-0000-0000000000b2' }) -Relationship @($relationship) -Scope 'AllInMaster' *>&1
            )
            $joined = (@(Get-DetailLine -Output $captured)) -join [Environment]::NewLine

            $joined | Should -Not -Match 'Konfigurierte Member in der Konfiguration:'
        }

        It 'keeps the operational detail lines visible inside the details view' {
            $relationship = [pscustomobject]@{
                RelationshipId            = 'rel-1'
                Status                    = 'active'
                DisplayName               = 'Bnk-Tier0-01'
                GoverningTenantId         = '00000000-0000-0000-0000-0000000000a1'
                GovernedTenantId          = '00000000-0000-0000-0000-0000000000b2'
                GovernedTenantName        = 'Member 1'
                MemberName                = 'Member 1'
                MemberTenantFqdn          = 'member1.example.com'
                MemberOrder               = 1
                PolicyTemplateId          = 'tpl-1'
                PolicyTemplateDisplayName = 'Bnk-Tier0-01'
                PolicyTemplateVersion     = 4
                CreatedDateTime           = [DateTime]::UtcNow
                RelationshipType          = 'governance'
                CreatedType               = 'default'
                DelegatedRoleSnapshot     = @()
                ApplicationSnapshot       = @()
                MemberConfigurationState  = 'Konfiguriert'
                TemplateManagementState   = 'ManagedTemplate'
                TemplateExists            = $true
                IsSystemRelationship      = $false
                OriginalObject            = [pscustomobject]@{ id = 'rel-1' }
            }
            $result = [pscustomobject]@{ Output = @($relationship) }
            $context = [pscustomobject]@{
                GoverningTenantFqdn = 'master.example.com'
                Member              = @([pscustomobject]@{ MemberName = 'Member 1'; MemberTenantFqdn = 'member1.example.com'; TenantId = '00000000-0000-0000-0000-0000000000b2' })
                RelationshipStatus  = 'Active'
                Scope               = 'AllInMaster'
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen anzeigen' -Selection '3' -Result $result -Context $context -HostUi $ui *>&1
            )
            $joined = (@(Get-DetailLine -Output $captured)) -join [Environment]::NewLine

            $joined | Should -Match 'Konfigurierte Member in der Konfiguration: 1'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Match 'Governed-Tenant-ID: 00000000-0000-0000-0000-0000000000b2'
        }

        It 'keeps the direct focused scripts free of the interactive details navigation' {
            $focusedScripts = @(
                'Get-GovernanceTemplate.ps1'
                'Get-GovernanceRelationship.ps1'
                'Compare-GovernanceRelationship.ps1'
                'Update-GovernanceRelationship.ps1'
                'Remove-GovernanceRelationshipCandidate.ps1'
                'Invoke-GovernanceTenantOnboarding.ps1'
            )

            foreach ($scriptName in $focusedScripts) {
                $path = Join-Path -Path $script:RelationshipsRoot -ChildPath $scriptName

                if (-not (Test-Path -LiteralPath $path)) {
                    continue
                }

                $text = [System.IO.File]::ReadAllText($path)
                $text | Should -Not -Match 'Show-GovernanceOperationDetails' -Because "$scriptName must stay non-interactive"
                $text | Should -Not -Match '\[D\] Ausgabedetails' -Because "$scriptName must stay non-interactive"
            }
        }

        It 'keeps the interactive details navigation out of the planned operation 7' {
            $launcherText = [System.IO.File]::ReadAllText($script:LauncherPath)

            $launcherText | Should -Match 'Show-GovernancePlannedOperation'
            $launcherText | Should -Not -Match 'Show-GovernanceOperationDetails -Selection ''7'''
        }
    }
}
Describe 'Compact option 4 comparison report (task 4)' {
    BeforeAll {
        # Einheitliche Hilfsfunktion: schreibt die erzeugten Konsolenzeilen getrimmt zurück.
        function Get-ComparisonLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }

        function New-ComparisonMember {
            param(
                [string] $Name,
                [string] $Fqdn,
                [string] $TenantId,
                [string] $State = 'Maintenance',
                [hashtable] $Counts = @{},
                [object[]] $Assessments = @(),
                [string] $Error = ''
            )

            $counterValues = @{
                Current                = 0
                Missing                = 0
                Stale                  = 0
                PendingRequest         = 0
                Orphan                 = 0
                Empty                  = 0
                OtherGroup             = 0
                DuplicateRelationships = 0
                DuplicateRequests      = 0
                UnknownRequest         = 0
                DataUnavailable        = 0
            }

            foreach ($key in @($Counts.Keys)) {
                $counterValues[$key] = [int] $Counts[$key]
            }

            return [pscustomobject]@{
                MemberName       = $Name
                MemberTenantFqdn = $Fqdn
                MemberTenantId   = $TenantId
                AssessmentState  = $State
                Counts           = [pscustomobject] $counterValues
                Assessments      = @($Assessments)
                Error            = $Error
            }
        }

        function New-ComparisonAssessment {
            param(
                [string] $TemplateName,
                [string] $TemplateId,
                [string] $RelationshipState,
                [string] $RequestState = 'None',
                [object] $CurrentVersion = $null,
                [object] $DesiredVersion = $null,
                [object[]] $RelationshipIds = @(),
                [object[]] $RequestIds = @(),
                [object[]] $PendingRequestIds = @(),
                [string] $Reason = '',
                [bool] $TemplateEmpty = $false,
                [bool] $DuplicateActiveRelationships = $false,
                [bool] $DuplicatePendingRequests = $false
            )

            return [pscustomobject]@{
                TemplateDisplayName          = $TemplateName
                TemplateId                   = $TemplateId
                RelationshipState            = $RelationshipState
                RequestState                 = $RequestState
                CurrentRelationshipVersion   = $CurrentVersion
                DesiredTemplateVersion       = $DesiredVersion
                RelationshipIds              = [string[]] @($RelationshipIds)
                RequestIds                   = [string[]] @($RequestIds)
                PendingRequestIds            = [string[]] @($PendingRequestIds)
                ClassificationReason         = $Reason
                TemplateEmpty                = $TemplateEmpty
                DuplicateActiveRelationships = $DuplicateActiveRelationships
                DuplicatePendingRequests     = $DuplicatePendingRequests
            }
        }
    }

    BeforeEach {
        $script:ConsoleWidthOverride = 120
    }

    Context 'single Member without deviations' {
        It 'renders the compact Member002 report with only Current, Missing and Stale' {
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'm365x61557987.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 3 }
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'BEZIEHUNGSPFLEGE - VERGLEICHSERGEBNIS'
            $lines | Should -Contain 'Member002 | m365x61557987.onmicrosoft.com'
            $lines | Should -Contain 'Current: 3 | Missing: 0 | Stale: 0'
            $lines | Should -Contain 'Keine Abweichungen festgestellt.'
            $joined | Should -Not -Match 'MEMBER-ÜBERSICHT'
            $joined | Should -Not -Match 'NÄCHSTE SCHRITTE'
            $joined | Should -Not -Match 'WEITERE BEFUNDE'
            $joined | Should -Not -Match 'HANDLUNGSBEDARF'
            $joined | Should -Not -Match 'Member geprüft:'
        }

        It 'suppresses every zero counter except the three mandatory counters' {
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.example.com' -TenantId 'id-2' -Counts @{ Current = 3 }
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $counters = @(Get-CounterItem @(Get-ComparisonLine -Output $captured))

            foreach ($suppressed in @(
                    'PendingRequest: 0'
                    'Orphan: 0'
                    'Empty: 0'
                    'OtherGroup: 0'
                    'Doppelte Beziehungen: 0'
                    'Doppelte Requests: 0'
                    'Unklarer Requeststatus: 0'
                    'Daten nicht verfügbar: 0'
                    'Fehlgeschlagene Member: 0'
                    'Verarbeitete Member: 1'
                )) {
                $counters | Should -Not -Contain $suppressed
            }

            $counters | Should -Contain 'Current: 3'
            $counters | Should -Contain 'Missing: 0'
            $counters | Should -Contain 'Stale: 0'
        }

        It 'never claims Keine Abweichungen when no Member was assessed successfully' {
            $results = @(
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.example.com' -TenantId 'id-1' -State 'Failed' -Error 'Member nicht erreichbar.'
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-ComparisonLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
            $joined | Should -Match 'FEHLGESCHLAGENE MEMBER'
            $joined | Should -Match 'Fehler: Member nicht erreichbar\.'
            $joined | Should -Match 'Die Gesamtbewertung ist unvollständig\.'
        }

        It 'never claims Keine Abweichungen when data is unavailable' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-1' -RelationshipState 'DataUnavailable' -Reason 'Zuweisungen fehlen.'
            $results = @(
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.example.com' -TenantId 'id-1' -Counts @{ DataUnavailable = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-ComparisonLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
            $joined | Should -Match 'Daten nicht verfügbar: 1'
            $joined | Should -Match 'Zuweisungen fehlen\.'
        }
    }

    Context 'multiple Members' {
        It 'renders one header, one block per Member and no duplicated Member summary' {
            $results = @(
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.onmicrosoft.com' -TenantId 'id-1' -Counts @{ Current = 3 }
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 2; Missing = 1; Stale = 1 } -Assessments @(
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Stale' -CurrentVersion 2 -DesiredVersion 3 -RelationshipIds @('rel-1') -Reason 'Version 2 entspricht nicht der Sollversion 3.'
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier2-01' -TemplateId 'tpl-2' -RelationshipState 'Missing' -DesiredVersion 1 -Reason 'Für das Template fehlt eine aktive Governance-Beziehung.'
                )
                New-ComparisonMember -Name 'Member003' -Fqdn 'member003.onmicrosoft.com' -TenantId 'id-3' -Counts @{ Current = 4 }
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Member geprüft: 3 | Mit Handlungsbedarf: 1'
            $lines | Should -Contain 'Member001 | member001.onmicrosoft.com'
            $lines | Should -Contain 'Member002 | member002.onmicrosoft.com'
            $lines | Should -Contain 'Member003 | member003.onmicrosoft.com'
            $lines | Should -Contain 'Current: 2 | Missing: 1 | Stale: 1'

            # Die Member-Zusammenfassung erscheint genau einmal; die Identität gruppiert zusätzlich den Handlungsbedarf.
            @($lines | Where-Object { $_ -eq 'Current: 2 | Missing: 1 | Stale: 1' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq 'Current: 3 | Missing: 0 | Stale: 0' }).Count | Should -Be 1
            @($lines | Where-Object { $_ -eq 'Current: 4 | Missing: 0 | Stale: 0' }).Count | Should -Be 1
            $joined | Should -Not -Match 'MEMBER-ÜBERSICHT'
            $joined | Should -Not -Match 'NÄCHSTE SCHRITTE'
        }

        It 'keeps the complete reporting for mixed Member results' {
            $results = @(
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.onmicrosoft.com' -TenantId 'id-1' -Counts @{ Current = 3 }
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; Stale = 1 } -Assessments @(
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Stale' -CurrentVersion 1 -DesiredVersion 2 -RelationshipIds @('rel-1') -Reason 'Version 1 entspricht nicht der Sollversion 2.'
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-ComparisonLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'Member geprüft: 2 \| Mit Handlungsbedarf: 1'
            $joined | Should -Match 'Member001 \| member001\.onmicrosoft\.com'
            $joined | Should -Match 'Member002 \| member002\.onmicrosoft\.com'
            $joined | Should -Match 'Aktualisieren:'
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
        }
    }

    Context 'Stale and Missing presentation' {
        It 'renders a Stale relationship as a version transition without repeating the classification' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Stale' -CurrentVersion 2 -DesiredVersion 3 -RelationshipIds @('rel-1') -Reason 'Version 2 entspricht nicht der Sollversion 3.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 2; Stale = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'HANDLUNGSBEDARF'
            $lines | Should -Contain 'Aktualisieren:'
            @($lines | Where-Object { $_ -match '^Bnk-Tier1-01 \| v2 (?:->|.) v3$' }).Count | Should -Be 1
            $joined | Should -Not -Match 'Zustand: Stale'
            $joined | Should -Not -Match 'Aktion: Aktualisierung erforderlich'
            $joined | Should -Not -Match 'Beziehungszustand:'
            $joined | Should -Not -Match 'Requestzustand:'
        }

        It 'renders Missing relationships as numbered informational deployment findings' {
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; Missing = 2 } -Assessments @(
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier2-01' -TemplateId 'tpl-2' -RelationshipState 'Missing' -DesiredVersion 1 -Reason 'Für das Template fehlt eine aktive Governance-Beziehung.'
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier3-01' -TemplateId 'tpl-3' -RelationshipState 'Missing' -DesiredVersion 4 -Reason 'Für das Template fehlt eine aktive Governance-Beziehung.'
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Optional bereitstellen:'
            $lines | Should -Contain '1. Bnk-Tier2-01 | v1'
            $lines | Should -Contain '2. Bnk-Tier3-01 | v4'
            $joined | Should -Not -Match 'Aktualisieren:'
            $joined | Should -Not -Match 'Option \[5\]'
        }

        It 'renders mixed Missing and Stale findings in one Handlungsbedarf section' {
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; Missing = 1; Stale = 1 } -Assessments @(
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Stale' -CurrentVersion 2 -DesiredVersion 3 -RelationshipIds @('rel-1') -Reason 'Version 2 entspricht nicht der Sollversion 3.'
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier2-01' -TemplateId 'tpl-2' -RelationshipState 'Missing' -DesiredVersion 1 -Reason 'Für das Template fehlt eine aktive Governance-Beziehung.'
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)

            $lines | Should -Contain 'Aktualisieren:'
            $lines | Should -Contain 'Optional bereitstellen:'
            @($lines | Where-Object { $_ -match '^Bnk-Tier1-01 \| v2 (?:->|.) v3$' }).Count | Should -Be 1
            $lines | Should -Contain '1. Bnk-Tier2-01 | v1'
        }

        It 'does not offer an empty template as a deployment finding' {
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1 } -Assessments @(
                    New-ComparisonAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-0' -RelationshipState 'Missing' -DesiredVersion 1 -TemplateEmpty $true -Reason 'Das gültige Template ist leer und besitzt keine aktive Beziehung; ein Request ist nicht erforderlich.'
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-ComparisonLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Not -Match 'Optional bereitstellen:'
            $joined | Should -Not -Match 'Aktualisieren:'
        }
    }

    Context 'exceptional findings' {
        It 'keeps Orphan findings visible with the relationship ID and template ID' {
            $assessment = New-ComparisonAssessment -TemplateName 'Nicht verfügbar' -TemplateId 'policy-orphan' -RelationshipState 'Orphan' -RelationshipIds @('rel-orphan') -Reason "Die aktive Beziehung verweist auf die unbekannte Template-ID 'policy-orphan'."
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; Orphan = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'WEITERE BEFUNDE'
            $lines | Should -Contain 'Orphan: 1'
            $joined | Should -Match 'rel-orphan \| Die aktive Beziehung verweist auf die unbekannte Template-ID'
            $joined | Should -Match 'Template-ID: policy-orphan'
            $joined | Should -Match 'Option \[6\] Remove-GovernanceRelationshipCandidate'
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
        }

        It 'keeps Empty findings visible with the relationship ID' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-empty' -RelationshipState 'Empty' -RelationshipIds @('rel-empty') -Reason 'Das zugehörige aktive Template besitzt weder Rollen- noch Anwendungszuweisungen.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Empty = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Empty: 1'
            $joined | Should -Match 'Bnk-Tier0-01 \| Das zugehörige aktive Template'
            $joined | Should -Match 'Beziehung-ID: rel-empty'
            $joined | Should -Match 'Option \[6\] Remove-GovernanceRelationshipCandidate'
        }

        It 'keeps OtherGroup findings visible without treating them as work' {
            $assessment = New-ComparisonAssessment -TemplateName 'Atr-Tier1-01' -TemplateId 'tpl-other' -RelationshipState 'OtherGroup' -RelationshipIds @('rel-other') -Reason "Die aktive Beziehung verweist auf das bekannte Template 'tpl-other' außerhalb der Tenant-Gruppe."
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; OtherGroup = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'OtherGroup: 1'
            $joined | Should -Match 'Atr-Tier1-01 \| Die aktive Beziehung verweist auf das bekannte Template'
            $joined | Should -Match 'Beziehung-ID: rel-other'
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
        }

        It 'keeps pending requests visible with their request IDs and next step' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Current' -RequestState 'Pending' -RelationshipIds @('rel-1') -RequestIds @('req-1') -PendingRequestIds @('req-1') -Reason 'Mindestens eine aktive Beziehung verwendet Version 3.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; PendingRequest = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'PendingRequest: 1'
            $joined | Should -Match 'Request-ID: req-1'
            $joined | Should -Match 'Option \[5\] Update-GovernanceRelationship für ausstehende Requests'
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
        }

        It 'keeps duplicate active relationships visible with every relationship ID' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Current' -RelationshipIds @('rel-1', 'rel-2') -DuplicateActiveRelationships $true -Reason 'Mindestens eine aktive Beziehung verwendet Version 3.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; DuplicateRelationships = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Doppelte Beziehungen: 1'
            $joined | Should -Match '2 aktive Beziehungen'
            $joined | Should -Match 'Beziehungs-IDs: rel-1, rel-2'
        }

        It 'keeps duplicate pending requests visible with every request ID' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Current' -RequestState 'DuplicatePending' -RelationshipIds @('rel-1') -RequestIds @('req-1', 'req-2') -PendingRequestIds @('req-1', 'req-2') -DuplicatePendingRequests $true -Reason 'Mindestens eine aktive Beziehung verwendet Version 3.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; PendingRequest = 1; DuplicateRequests = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            (Get-CounterItem $lines) | Should -Contain 'Doppelte Requests: 1'
            $joined | Should -Match '2 ausstehende Requests'
            $joined | Should -Match 'Request-IDs: req-1, req-2'
        }

        It 'keeps an unknown request status visible with its structured reason' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Current' -RequestState 'Unknown' -RelationshipIds @('rel-1') -RequestIds @('req-1') -Reason 'Der Requeststatus ist nicht verlässlich auswertbar.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 1; UnknownRequest = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Unklarer Requeststatus: 1'
            $joined | Should -Match 'Der Requeststatus ist nicht verlässlich auswertbar\.'
            $joined | Should -Match 'Request-IDs: req-1'
        }

        It 'keeps unavailable data visible with the structured reason' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'DataUnavailable' -Reason 'Beziehungs- oder Template-Zuweisungsdaten sind nicht vollständig verfügbar.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ DataUnavailable = 1 } -Assessments @($assessment)
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Daten nicht verfügbar: 1'
            $joined | Should -Match 'Beziehungs- oder Template-Zuweisungsdaten sind nicht vollständig verfügbar\.'
        }
    }

    Context 'onboarding and failed assessments' {
        It 'keeps onboarding required and pending onboarding visible with the next step' {
            $results = @(
                New-ComparisonMember -Name 'Initial Member' -Fqdn 'initial.example.com' -TenantId 'initial-id' -State 'InitialOnboardingRequired'
                New-ComparisonMember -Name 'Pending Member' -Fqdn 'pending.example.com' -TenantId 'pending-id' -State 'PendingOnboarding'
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'ONBOARDING ERFORDERLICH'
            $lines | Should -Contain 'AUSSTEHENDES ONBOARDING'
            $joined | Should -Match 'Initial Member \| initial\.example\.com'
            $joined | Should -Match 'Pending Member \| pending\.example\.com'
            @($lines | Where-Object { $_ -eq 'Nächster Schritt: Option [1] Invoke-GovernanceTenantOnboarding' }).Count | Should -Be 2
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
        }

        It 'keeps failed assessments and their diagnostics visible' {
            $results = @(
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.example.com' -TenantId 'id-1' -State 'Failed' -Error 'Member konnte nicht gelesen werden.'
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'FEHLGESCHLAGENE MEMBER'
            $joined | Should -Match 'Member001 \| member001\.example\.com'
            $joined | Should -Match 'Fehler: Member konnte nicht gelesen werden\.'
            $joined | Should -Match 'Die Gesamtbewertung ist unvollständig\.'
        }

        It 'reports an ambiguous Member configuration as a failed assessment instead of assigning it' {
            $results = @(
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.example.com' -TenantId 'id-1' -State 'Failed' -Error 'Member ist mehreren Gruppen zugeordnet; die Konfiguration ist mehrdeutig.'
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-ComparisonLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'FEHLGESCHLAGENE MEMBER'
            $joined | Should -Match 'mehrdeutig'
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt\.'
        }
    }

    Context 'read-only guarantees and structured results' {
        It 'never calls Microsoft Graph and never changes the structured result' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Stale' -CurrentVersion 2 -DesiredVersion 3 -RelationshipIds @('rel-1') -Reason 'Version 2 entspricht nicht der Sollversion 3.'
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 2; Stale = 1 } -Assessments @($assessment)
            )
            $before = ($results | ConvertTo-Json -Depth 8)
            Mock Invoke-Graph { throw 'Der Vergleichsbericht muss lokal bleiben.' }

            $null = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $after = ($results | ConvertTo-Json -Depth 8)

            $after | Should -BeExactly $before
            Should -Invoke Invoke-Graph -Times 0 -Exactly
        }

        It 'keeps the complete comparison details available through [D] Ausgabedetails' {
            $assessment = New-ComparisonAssessment -TemplateName 'Bnk-Tier1-01' -TemplateId 'tpl-1' -RelationshipState 'Stale' -RequestState 'Pending' -CurrentVersion 2 -DesiredVersion 3 -RelationshipIds @('rel-1') -RequestIds @('req-1') -PendingRequestIds @('req-1') -Reason 'Version 2 entspricht nicht der Sollversion 3.'
            $result = [pscustomobject]@{
                Output = @(
                    New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 2; Stale = 1; PendingRequest = 1 } -Assessments @($assessment)
                )
            }
            $ui = New-FakeHostUi -Answers @('D', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen vergleichen' -Selection '4' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() })
            $joined = $lines -join [Environment]::NewLine

            $joined | Should -Match 'AUSGABEDETAILS'
            $joined | Should -Match 'Member002 \| member002\.onmicrosoft\.com'
            (Get-CounterItem $lines) | Should -Contain 'PendingRequest: 1'
            $joined | Should -Match 'VERALTETE BEZIEHUNGEN'
            $joined | Should -Match 'Template-ID: tpl-1'
            $joined | Should -Match 'Beziehung-ID: rel-1'
            $joined | Should -Match 'Request-ID: req-1'
            $joined | Should -Match 'Status: Pending'
        }

        It 'keeps the option 4 completion block free of duplicated comparison counters' {
            $result = [pscustomobject]@{
                Output = @(
                    New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId 'id-2' -Counts @{ Current = 3 }
                )
                ProcessedMembers          = 1
                ActionableMembers         = 0
                OnboardingRequiredMembers = 0
                PendingOnboardingMembers  = 0
                FailedMembers             = 0
                Missing                   = 0
                Stale                     = 0
                PendingRequest            = 0
                Orphan                    = 0
                Empty                     = 0
                OtherGroup                = 0
            }
            $presentation = Get-GovernanceOperationCompletionPresentation -Selection '4' -Outcome $result
            $ui = New-FakeHostUi -Answers @('H')
            $captured = @(
                Show-GovernanceOperationCompletion -OperationName 'Governance-Beziehungen vergleichen' -Outcome $presentation.Outcome -Summary @($presentation.Summary) -Selection '4' -Result $result -HostUi $ui *>&1
            )
            $lines = @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() })
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'AUSGABE ABGESCHLOSSEN'
            $lines | Should -Contain 'Vorgang: Governance-Beziehungen vergleichen'
            $lines | Should -Contain 'Ergebnis: Keine Abweichungen'
            $lines | Should -Contain 'Member geprüft: 1'
            $joined | Should -Not -Match 'Fehlende Beziehungen:'
            $joined | Should -Not -Match 'Veraltete Beziehungen:'
            $joined | Should -Not -Match 'Verwaiste Beziehungen:'
            $joined | Should -Not -Match 'Leere Beziehungen:'
            $joined | Should -Not -Match 'Andere Gruppe:'
            $joined | Should -Not -Match 'Fehlgeschlagene Member:'
            $lines | Should -Contain '[D] Ausgabedetails'
            $lines | Should -Contain '[H] Hauptmenü'
        }

        It 'leaves the completion presentation of options 1, 2, 3, 5 and 6 unchanged' {
            $option1 = Get-GovernanceOperationCompletionPresentation -Selection '1' -Outcome ([pscustomobject]@{
                    Output = @([pscustomobject]@{ Status = 'Onboarded'; RelationshipsVerified = 2 })
                })
            $option2 = Get-GovernanceOperationCompletionPresentation -Selection '2' -Outcome ([pscustomobject]@{
                    Output = @([pscustomobject]@{ TemplateManagementState = 'ManagedTemplate' })
                })
            $option3 = Get-GovernanceOperationCompletionPresentation -Selection '3' -Outcome ([pscustomobject]@{
                    Output = @([pscustomobject]@{ GovernedTenantId = 'id-1'; MemberConfigurationState = 'Konfiguriert' })
                })
            $option5 = Get-GovernanceOperationCompletionPresentation -Selection '5' -Outcome ([pscustomobject]@{
                    Output = @([pscustomobject]@{ Status = 'Updated' })
                    ProcessedMembers = 1
                    UpdatedMembers = 1
                })
            $option6 = Get-GovernanceOperationCompletionPresentation -Selection '6' -Outcome ([pscustomobject]@{
                    Output = @([pscustomobject]@{ Status = 'Terminated' })
                    ProcessedMembers = 1
                    CleanedMembers = 1
                })

            $option1.Summary[0].Label | Should -BeExactly 'Member geprüft'
            $option2.Summary[0].Label | Should -BeExactly 'Templates gefunden'
            $option3.Summary[0].Label | Should -BeExactly 'Beziehungen gefunden'
            $option5.Summary[0].Label | Should -BeExactly 'Member geprüft'
            $option6.Summary[0].Label | Should -BeExactly 'Member geprüft'
            @($option5.Summary | Where-Object { $_.Label -eq 'Member aktualisiert' }).Count | Should -Be 1
            @($option6.Summary | Where-Object { $_.Label -eq 'Beziehungen beendet' }).Count | Should -Be 1
        }
    }

    Context 'deterministic ordering and case-insensitive identity' {
        It 'keeps the result order and deduplicates Members case-insensitively' {
            $results = @(
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId '0ABF2C12-AFAE-4EEC-928F-C24449740BC5' -Counts @{ Current = 3 }
                New-ComparisonMember -Name 'Member001' -Fqdn 'member001.onmicrosoft.com' -TenantId 'id-1' -Counts @{ Current = 1 }
                New-ComparisonMember -Name 'Member002' -Fqdn 'member002.onmicrosoft.com' -TenantId '0abf2c12-afae-4eec-928f-c24449740bc5' -Counts @{ Current = 3 }
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-ComparisonLine -Output $captured)

            @($lines | Where-Object { $_ -eq 'Member002 | member002.onmicrosoft.com' }).Count | Should -Be 1
            $lines | Should -Contain 'Member geprüft: 2 | Mit Handlungsbedarf: 0'
            $member002Index = [array]::IndexOf($lines, 'Member002 | member002.onmicrosoft.com')
            $member001Index = [array]::IndexOf($lines, 'Member001 | member001.onmicrosoft.com')
            $member002Index | Should -BeLessThan $member001Index
        }
    }
}

Describe 'Shared relationship maintenance eligibility (task 1)' {
    BeforeAll {
        $script:EligibilityMasterId = '3d2f8d8e-8f3a-4f56-8f0a-6b6a9d4a2c11'
        $script:EligibilityMemberId = '0abf2c12-afae-4eec-928f-c24449740bc5'
        $script:EligibilityManagedTemplateId = '11111111-1111-1111-1111-111111111111'
        $script:EligibilityUntrackedTemplateId = '22222222-2222-2222-2222-222222222222'

        function New-EligibilityTemplate {
            param(
                [string] $Id = $script:EligibilityManagedTemplateId,
                [string] $DisplayName = 'Bnk-Tier0-01',
                [object] $Version = 2,
                [string] $State = 'ManagedTemplate'
            )

            return [pscustomobject]@{
                Id                               = $Id
                DisplayName                      = $DisplayName
                Version                          = $Version
                TemplateManagementState          = $State
                RoleAssignmentsAvailable         = $true
                ApplicationAssignmentsAvailable  = $true
            }
        }

        function New-EligibilityInventory {
            param(
                [object[]] $Templates = @(),
                [bool] $Complete = $true
            )

            $byId = [System.Collections.Generic.Dictionary[string, object]]::new(
                [System.StringComparer]::OrdinalIgnoreCase
            )

            foreach ($template in @($Templates)) {
                $byId[[string] $template.Id] = $template
            }

            return [pscustomobject]@{
                Templates                 = [object[]] @($Templates)
                TemplateById              = $byId
                TemplateInventoryComplete = $Complete
                TemplateInventoryIssue    = if ($Complete) { '' } else { 'Das Template-Inventar ist unvollständig.' }
            }
        }

        function New-EligibilityRelationship {
            param(
                [string] $Id = 'rel-1',
                [string] $PolicyId = $script:EligibilityManagedTemplateId,
                [object] $Version = 1,
                [string] $Status = 'active',
                [string] $GovernedTenantId = $script:EligibilityMemberId,
                [string] $GoverningTenantId = $script:EligibilityMasterId,
                [string] $CreatedType = 'approvedByAdmin'
            )

            return [pscustomobject]@{
                id                = $Id
                governingTenantId = $GoverningTenantId
                governedTenantId  = $GovernedTenantId
                status            = $Status
                createdType       = $CreatedType
                policySnapshot    = [pscustomobject]@{ policyId = $PolicyId; version = $Version }
            }
        }

        function New-EligibilityMember {
            param(
                [string] $TenantId = $script:EligibilityMemberId,
                [bool] $Resolved = $true,
                [string] $State = 'Configured'
            )

            return [pscustomobject]@{
                MemberName            = 'Member002'
                MemberTenantFqdn      = 'm365x61557987.onmicrosoft.com'
                MemberTenantId        = $TenantId
                TenantId              = $TenantId
                ConfigurationResolved = $Resolved
                ConfigurationState    = $State
            }
        }

        function Invoke-Eligibility {
            param(
                [object] $Relationship,
                [object] $ConfiguredMember,
                [object] $TemplateInventory,
                [object[]] $RelationshipInventory = @(),
                [string] $GoverningTenantId = $script:EligibilityMasterId,
                [string] $GovernedTenantId = $script:EligibilityMemberId
            )

            return Test-GovernanceRelationshipMaintenanceEligibility -Relationship $Relationship -GoverningTenantId $GoverningTenantId -GovernedTenantId $GovernedTenantId -ConfiguredMember $ConfiguredMember -TemplateInventory $TemplateInventory -RelationshipInventory $RelationshipInventory
        }

        $script:EligibilityInventory = New-EligibilityInventory -Templates @(
            (New-EligibilityTemplate -Id $script:EligibilityManagedTemplateId -DisplayName 'Bnk-Tier0-01' -Version 2 -State 'ManagedTemplate')
            (New-EligibilityTemplate -Id $script:EligibilityUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2 -State 'UntrackedTemplate')
        )
        $script:EligibilityMember = New-EligibilityMember
    }

    Context 'template classification is preserved' {
        It 'keeps a managed template name as ManagedTemplate' {
            $classification = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{
                    id          = $script:EligibilityManagedTemplateId
                    displayName = 'Bnk-Tier0-01'
                })

            $classification.TemplateManagementState | Should -BeExactly 'ManagedTemplate'
            $classification.ManagedPrefix | Should -BeExactly 'Bnk'
        }

        It 'keeps a non-managed template name as UntrackedTemplate' {
            foreach ($name in @('LAB-DirectoryReaders', 'Nikita´s App')) {
                $classification = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{
                        id          = $script:EligibilityUntrackedTemplateId
                        displayName = $name
                    })

                $classification.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
                $classification.ManagedPrefix | Should -BeExactly ''
            }
        }

        It 'keeps the system template as DefaultTemplate' {
            $classification = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{
                    id          = 'default'
                    displayName = 'Default'
                })

            $classification.TemplateManagementState | Should -BeExactly 'DefaultTemplate'
        }

        It 'keeps a managed name with an invalid template ID as MalformedManagedTemplate' {
            $classification = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{
                    id          = 'ungültige id!'
                    displayName = 'Bnk-Tier0-01'
                })

            $classification.TemplateManagementState | Should -BeExactly 'MalformedManagedTemplate'
        }

        It 'keeps a template without usable identity as UnknownTemplateData' {
            $classification = Get-GovernanceTemplateManagementClassification -Template ([pscustomobject]@{
                    id          = ''
                    displayName = 'LAB-DirectoryReaders'
                })

            $classification.TemplateManagementState | Should -BeExactly 'UnknownTemplateData'
        }
    }

    Context 'eligible existing relationships' {
        It 'marks a managed Current relationship as eligible' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Current'
            $result.TemplateManagementState | Should -BeExactly 'ManagedTemplate'
            $result.BlockingReasons.Count | Should -Be 0
        }

        It 'marks a managed Stale relationship as eligible' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 1) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Stale'
            $result.RelationshipVersion | Should -Be 1
            $result.CurrentTemplateVersion | Should -Be 2
        }

        It 'marks an untracked Current relationship as eligible' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId $script:EligibilityUntrackedTemplateId -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Current'
            $result.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }

        It 'marks an untracked Stale relationship as eligible' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId $script:EligibilityUntrackedTemplateId -Version 1) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Stale'
            $result.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }

        It 'marks an untracked relationship without any naming prefix as eligible' {
            $inventory = New-EligibilityInventory -Templates @(
                (New-EligibilityTemplate -Id $script:EligibilityUntrackedTemplateId -DisplayName 'Nikita´s App' -Version 3 -State 'UntrackedTemplate')
            )
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId $script:EligibilityUntrackedTemplateId -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $inventory

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Stale'
            $result.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }

        It 'matches by TemplateId even when the display name differs' {
            $inventory = New-EligibilityInventory -Templates @(
                (New-EligibilityTemplate -Id $script:EligibilityUntrackedTemplateId -DisplayName 'Ganz anderer Name' -Version 2 -State 'UntrackedTemplate')
            )
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId $script:EligibilityUntrackedTemplateId -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $inventory

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Current'
        }

        It 'compares GUIDs case-insensitively' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId $script:EligibilityUntrackedTemplateId.ToUpperInvariant() -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory -GoverningTenantId $script:EligibilityMasterId.ToUpperInvariant() -GovernedTenantId $script:EligibilityMemberId.ToUpperInvariant()

            $result.MaintenanceEligible | Should -BeTrue
            $result.MaintenanceState | Should -BeExactly 'Current'
        }

        It 'requires the exact configured Member tenant ID' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember (New-EligibilityMember -TenantId 'ffffffff-ffff-ffff-ffff-ffffffffffff') -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'GovernedTenantMismatch'
        }

        It 'requires the exact Master tenant ID' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2 -GoverningTenantId 'ffffffff-ffff-ffff-ffff-ffffffffffff') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'GoverningTenantMismatch'
        }
    }

    Context 'version semantics' {
        It 'treats equal versions as Current' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceState | Should -BeExactly 'Current'
        }

        It 'treats an older snapshot version as Stale' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 1) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceState | Should -BeExactly 'Stale'
        }

        It 'never treats a newer snapshot version as Stale' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 5) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.MaintenanceState | Should -BeExactly 'Blocked'
            $result.BlockingReasonCodes | Should -Contain 'RelationshipVersionAhead'
        }

        It 'blocks a missing relationship version' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version $null) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'RelationshipVersionUnavailable'
            $result.RelationshipStateHint | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks a malformed relationship version' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 'keine Zahl') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'RelationshipVersionUnavailable'
        }

        It 'blocks a malformed template version' {
            $inventory = New-EligibilityInventory -Templates @(
                (New-EligibilityTemplate -Id $script:EligibilityManagedTemplateId -Version 'keine Zahl')
            )
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 1) -ConfiguredMember $script:EligibilityMember -TemplateInventory $inventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'TemplateVersionUnavailable'
        }
    }

    Context 'safety cases' {
        It 'blocks an inactive relationship' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Status 'pending') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'RelationshipNotActive'
        }

        It 'blocks a terminated relationship' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Status 'terminated') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'RelationshipNotActive'
        }

        It 'blocks an automatically created relationship' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -CreatedType 'addOnTenant') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'AutomaticRelationship'
        }

        It 'blocks duplicate active relationships for the same template' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Id 'rel-1' -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory -RelationshipInventory @(
                (New-EligibilityRelationship -Id 'rel-1' -Version 2)
                (New-EligibilityRelationship -Id 'rel-2' -Version 2)
            )

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'DuplicateActiveRelationships'
        }

        It 'counts the evaluated relationship itself when it is absent from the inventory' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Id 'rel-1' -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory -RelationshipInventory @(
                (New-EligibilityRelationship -Id 'rel-2' -Version 2)
            )

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'DuplicateActiveRelationships'
        }

        It 'blocks a missing referenced template and keeps the Orphan hint' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId '33333333-3333-3333-3333-333333333333') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'TemplateMissing'
            $result.RelationshipStateHint | Should -BeExactly 'Orphan'
            $result.TemplateManagementState | Should -BeExactly ''
        }

        It 'blocks an incomplete template inventory' {
            $inventory = New-EligibilityInventory -Templates @(
                (New-EligibilityTemplate -Id $script:EligibilityManagedTemplateId -Version 2)
            ) -Complete $false
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $inventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'TemplateInventoryIncomplete'
            $result.RelationshipStateHint | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks when no template inventory is supplied' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $null

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'TemplateInventoryIncomplete'
        }

        It 'blocks an ambiguous Member configuration' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember (New-EligibilityMember -Resolved $false -State 'AmbiguousMemberConfiguration') -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'MemberConfigurationAmbiguous'
        }

        It 'blocks an unconfigured Member' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $null -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'MemberNotConfigured'
        }

        It 'blocks an unresolved Member identity' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember (New-EligibilityMember -Resolved $false) -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'MemberIdentityUnresolved'
        }

        It 'blocks a Member tenant mismatch' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory -GovernedTenantId 'ffffffff-ffff-ffff-ffff-ffffffffffff'

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'GovernedTenantMismatch'
        }

        It 'blocks a missing RelationshipId' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Id '' -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'RelationshipIdMissing'
            $result.RelationshipStateHint | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks a missing PolicyTemplateId' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId '' -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'PolicyTemplateIdMissing'
            $result.RelationshipStateHint | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks unavailable relationship data' {
            $result = Invoke-Eligibility -Relationship $null -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.MaintenanceState | Should -BeExactly 'Blocked'
            $result.BlockingReasonCodes | Should -Contain 'RelationshipDataUnavailable'
            $result.RelationshipStateHint | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks a conflicting template identity' {
            $inventory = New-EligibilityInventory -Templates @(
                (New-EligibilityTemplate -Id $script:EligibilityManagedTemplateId -Version 2)
            )
            $inventory.TemplateById[$script:EligibilityManagedTemplateId] = New-EligibilityTemplate -Id 'anders' -Version 2
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $inventory

            $result.MaintenanceEligible | Should -BeFalse
            $result.BlockingReasonCodes | Should -Contain 'TemplateIdentityMismatch'
        }
    }

    Context 'contract shape and purity' {
        It 'returns the documented structured contract' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            foreach ($propertyName in @(
                    'RelationshipId'
                    'GovernedTenantId'
                    'GoverningTenantId'
                    'PolicyTemplateId'
                    'TemplateManagementState'
                    'RelationshipVersion'
                    'CurrentTemplateVersion'
                    'MaintenanceEligible'
                    'MaintenanceState'
                    'BlockingReasons'
                    'BlockingReasonCodes'
                    'RelationshipStateHint'
                )) {
                $result.PSObject.Properties.Name | Should -Contain $propertyName
            }

            $result.RelationshipId | Should -BeExactly 'rel-1'
            $result.GovernedTenantId | Should -BeExactly $script:EligibilityMemberId
            $result.GoverningTenantId | Should -BeExactly $script:EligibilityMasterId
            $result.PolicyTemplateId | Should -BeExactly $script:EligibilityManagedTemplateId
        }

        It 'formats blocking reasons as code and plain text' {
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -Status 'terminated') -ConfiguredMember $script:EligibilityMember -TemplateInventory $script:EligibilityInventory

            $result.BlockingReasons.Count | Should -BeGreaterThan 0
            $result.BlockingReasons[0] | Should -Match '^RelationshipNotActive: '
        }

        It 'does not mutate the relationship, the Member or the inventory' {
            $relationship = New-EligibilityRelationship -Version 1
            $member = New-EligibilityMember
            $inventory = $script:EligibilityInventory
            $relationshipBefore = $relationship | ConvertTo-Json -Depth 6 -Compress
            $memberBefore = $member | ConvertTo-Json -Depth 6 -Compress
            $inventoryBefore = $inventory | ConvertTo-Json -Depth 6 -Compress

            $null = Invoke-Eligibility -Relationship $relationship -ConfiguredMember $member -TemplateInventory $inventory

            ($relationship | ConvertTo-Json -Depth 6 -Compress) | Should -Be $relationshipBefore
            ($member | ConvertTo-Json -Depth 6 -Compress) | Should -Be $memberBefore
            ($inventory | ConvertTo-Json -Depth 6 -Compress) | Should -Be $inventoryBefore
        }

        It 'never calls Graph, authentication, PIM or a focused script' {
            $relationshipsText = [System.IO.File]::ReadAllText((Join-Path -Path $script:ToolkitRoot -ChildPath 'Relationships.ps1'))
            $ast = [System.Management.Automation.Language.Parser]::ParseInput($relationshipsText, [ref] $null, [ref] $null)
            $definition = @(
                $ast.FindAll({
                        param($node)

                        $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
                        $node.Name -eq 'Test-GovernanceRelationshipMaintenanceEligibility'
                    }, $true)
            )

            $definition.Count | Should -Be 1
            $body = $definition[0].Extent.Text

            $body | Should -Not -Match 'Invoke-MgGraphRequest'
            $body | Should -Not -Match 'Invoke-AzureApiRequest'
            $body | Should -Not -Match 'Connect-AzureApiEngine'
            $body | Should -Not -Match 'Invoke-GovernancePim'
            $body | Should -Not -Match 'Invoke-GovernanceToolkitScript'
            $body | Should -Not -Match 'New-GovernanceRequest'
            $body | Should -Not -Match 'Invoke-GovernanceMaintenanceUpdate'
            $body | Should -Not -Match 'Get-GovernanceManagedTemplateNameMatch'
            $body | Should -Not -Match 'ManagedTemplateNamePattern'
        }

        It 'is wired into the option 4 assessment but never into a mutation path' {
            # Nur echte Aufrufe zählen; Kommentar- und Hilfetexte, die den Funktionsnamen nennen, werden ignoriert.
            $callPattern = '(?m)^\s*(?!function\s)[^\r\n]*Test-GovernanceRelationshipMaintenanceEligibility\s*(?:@|\()'
            $relationshipsText = [System.IO.File]::ReadAllText(
                (Join-Path -Path $script:ToolkitRoot -ChildPath 'Relationships.ps1')
            )
            $callSites = @([regex]::Matches($relationshipsText, $callPattern))

            # Genau ein Aufruf: die lesende Bewertung bestehender Beziehungen in Invoke-GovernanceMaintenanceAssessment.
            $callSites.Count | Should -Be 1

            foreach ($moduleName in @('Termination.ps1', 'Console.ps1')) {
                $moduleText = [System.IO.File]::ReadAllText((Join-Path -Path $script:ToolkitRoot -ChildPath $moduleName))
                $mutationCallSites = @([regex]::Matches($moduleText, $callPattern))

                $mutationCallSites.Count | Should -Be 0 -Because "$moduleName must not call the eligibility function"
            }
        }
    }

    Context 'regression of the existing operations' {
        It 'does not treat an untracked template as an automatic Missing candidate' {
            $inventory = New-EligibilityInventory -Templates @(
                (New-EligibilityTemplate -Id $script:EligibilityUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2 -State 'UntrackedTemplate')
            )
            $result = Invoke-Eligibility -Relationship (New-EligibilityRelationship -PolicyId $script:EligibilityUntrackedTemplateId -Version 2) -ConfiguredMember $script:EligibilityMember -TemplateInventory $inventory

            $result.MaintenanceState | Should -BeExactly 'Current'
            $result.MaintenanceEligible | Should -BeTrue
            $result.RelationshipStateHint | Should -BeExactly ''
        }

        It 'keeps the option 4 comparison classification unchanged for managed templates' {
            $template = [pscustomobject]@{
                Id                               = $script:EligibilityUntrackedTemplateId
                DisplayName                      = 'LAB-DirectoryReaders'
                Version                          = 2
                RoleAssignmentsAvailable         = $true
                ApplicationAssignmentsAvailable  = $true
                RoleCount                        = 1
                ApplicationCount                 = 1
            }
            $relationship = [pscustomobject]@{
                id                = 'rel-1'
                governingTenantId = $script:EligibilityMasterId
                governedTenantId  = $script:EligibilityMemberId
                status            = 'active'
                createdType       = 'approvedByAdmin'
                policySnapshot    = [pscustomobject]@{ policyId = $script:EligibilityUntrackedTemplateId; version = 1 }
            }
            $assessment = New-GovernanceMaintenanceAssessmentItem -Member $script:EligibilityMember -Template $template -Relationship @($relationship) -Request @()

            $assessment.RelationshipState | Should -BeExactly 'Stale'
            # Die Zulässigkeitsfelder sind additiv; ohne Übergabe bleiben sie neutral.
            $assessment.MaintenanceEligible | Should -BeNullOrEmpty
            $assessment.MaintenanceState | Should -BeExactly ''
            @($assessment.MaintenanceBlockingReasons).Count | Should -Be 0
        }

        It 'keeps the option 6 termination guard unchanged' {
            $relationship = New-EligibilityRelationship -Version 2

            Test-TerminationEligible -Relationship $relationship | Should -BeTrue
            Test-TerminationEligible -Relationship (New-EligibilityRelationship -Status 'terminated') | Should -BeFalse
            Test-TerminationEligible -Relationship (New-EligibilityRelationship -CreatedType 'addOnTenant') | Should -BeFalse
        }

        It 'keeps the managed relationship filter unchanged' {
            Test-ManagedRelationship -Relationship (New-EligibilityRelationship -Version 2) | Should -BeTrue
            Test-ManagedRelationship -Relationship (New-EligibilityRelationship -Status 'terminated') | Should -BeFalse
            Test-ManagedRelationship -Relationship (New-EligibilityRelationship -CreatedType 'addOnTenant') | Should -BeFalse
            Test-ManagedRelationship -Relationship (New-EligibilityRelationship -PolicyId 'default') | Should -BeFalse
        }
    }
}

Describe 'Untracked template drift detection in option 4 (task 2)' {
    BeforeAll {
        $script:DriftMasterId = '3d2f8d8e-8f3a-4f56-8f0a-6b6a9d4a2c11'
        $script:DriftMemberId = '0abf2c12-afae-4eec-928f-c24449740bc5'
        $script:DriftManagedTemplateId = '11111111-1111-1111-1111-111111111111'
        $script:DriftUntrackedTemplateId = '22222222-2222-2222-2222-222222222222'

        function New-DriftTemplate {
            param(
                [string] $Id = $script:DriftManagedTemplateId,
                [string] $DisplayName = 'Bnk-Tier0-01',
                [object] $Version = 3,
                [int] $Roles = 1,
                [int] $Applications = 0
            )

            $roleAssignments = @()
            if ($Roles -gt 0) {
                $roleAssignments = @([pscustomobject]@{
                        groupDisplayName = 'GDAP-Drift'
                        roleTemplates    = @([pscustomobject]@{ id = 'role-1'; name = 'Rolle 1' })
                    })
            }

            $applicationAssignments = @()
            if ($Applications -gt 0) {
                $applicationAssignments = @([pscustomobject]@{
                        appId       = 'app-1'
                        displayName = 'Anwendung 1'
                    })
            }

            return [pscustomobject]@{
                Id                                     = $Id
                DisplayName                            = $DisplayName
                Description                            = 'Drift-Template'
                Version                                = $Version
                Tier                                   = 0
                Part                                   = 1
                RoleCount                              = $Roles
                ApplicationCount                       = $Applications
                RoleAssignmentsAvailable               = $true
                ApplicationAssignmentsAvailable        = $true
                RoleAssignmentsIssue                   = ''
                ApplicationAssignmentsIssue            = ''
                DelegatedAdministrationRoleAssignments = $roleAssignments
                MultiTenantApplicationsToProvision     = $applicationAssignments
            }
        }

        function New-DriftMember {
            param(
                [string] $Fqdn = 'member1.example.com',
                [string] $TenantId = $script:DriftMemberId,
                [string] $Name = 'Member 1',
                [string] $Group = 'tenantGroupBank',
                [string] $Prefix = 'Bnk'
            )

            return [pscustomobject]@{
                MemberName            = $Name
                MemberTenantFqdn      = $Fqdn
                TenantId              = $TenantId
                MemberTenantId        = $TenantId
                Group                 = $Group
                Prefix                = $Prefix
                ConfigurationState    = 'Configured'
                ConfigurationResolved = $true
                ConfigurationError    = ''
            }
        }

        function New-DriftRelationship {
            param(
                [string] $Id,
                [string] $PolicyId,
                [object] $Version = 3,
                [string] $Status = 'active',
                [string] $CreatedType = 'approvedByAdmin',
                [string] $GovernedTenantId = $script:DriftMemberId
            )

            return [pscustomobject]@{
                id                = $Id
                governedTenantId  = $GovernedTenantId
                governingTenantId = $script:DriftMasterId
                status            = $Status
                createdType       = $CreatedType
                policySnapshot    = [pscustomobject]@{ policyId = $PolicyId; version = $Version }
            }
        }

        # Einheitlicher Aufruf des Assessments mit genau einem verwalteten und optional einem nicht nachverfolgten Template.
        function Invoke-DriftAssessment {
            param(
                [object[]] $Relationship = @(),
                [object[]] $Member = @(),
                [object] $ManagedTemplate = $null,
                [object] $UntrackedTemplate = $null,
                [object[]] $Request = @(),
                [bool] $ManagedTemplateStateMissing = $false
            )

            $script:DriftManaged = if ($null -ne $ManagedTemplate) { $ManagedTemplate } else { New-DriftTemplate }
            $script:DriftUntracked = $UntrackedTemplate
            $script:DriftRequests = @($Request)
            $script:DriftManagedStateMissing = $ManagedTemplateStateMissing
            $script:DriftMembers = if ($Member.Count -gt 0) { @($Member) } else { @(New-DriftMember) }

            Mock Get-ManagedTemplate {
                $managedEntry = [pscustomobject]@{
                    Id          = $script:DriftManaged.Id
                    DisplayName = $script:DriftManaged.DisplayName
                    Version     = $script:DriftManaged.Version
                }

                if (-not $script:DriftManagedStateMissing) {
                    $managedEntry | Add-Member -NotePropertyName 'TemplateManagementState' -NotePropertyValue 'ManagedTemplate'
                }

                $AllTemplate.Add($managedEntry)

                if ($null -ne $script:DriftUntracked) {
                    $AllTemplate.Add([pscustomobject]@{
                            Id                      = $script:DriftUntracked.Id
                            DisplayName             = $script:DriftUntracked.DisplayName
                            Version                 = $script:DriftUntracked.Version
                            TemplateManagementState = 'UntrackedTemplate'
                        })
                }

                return $script:DriftManaged
            }
            Mock Get-GovernanceRequest { return $script:DriftRequests }

            $parameters = @{
                MasterSession          = [pscustomobject]@{ TenantId = $script:DriftMasterId }
                GoverningTenantFqdn    = 'master.example.com'
                ConfigurationPath      = 'C:\Config\governanceRelationships.json'
                PrefetchedRelationship = @($Relationship)
                PrefetchedMember       = @($script:DriftMembers)
            }

            return @(Invoke-GovernanceMaintenanceAssessment @parameters)
        }

        function Get-DriftAssessmentItem {
            param(
                [object[]] $Result,
                [string] $TemplateId
            )

            return @(
                @($Result)[0].Assessments |
                    Where-Object { [string] $_.TemplateId -eq $TemplateId }
            )[0]
        }
    }

    BeforeEach {
        Mock Assert-SessionKind {}
        Mock Get-MemberPreflightError {}
        Mock Resolve-GovernanceTenantId {}
        Mock Get-AllGovernanceRelationship {}
    }

    Context 'managed templates keep their existing classification' {
        It 'keeps a managed Current relationship Current and marks it as ManagedTemplate' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $managed.Id

            $item.RelationshipState | Should -BeExactly 'Current'
            $item.TemplateManagementState | Should -BeExactly 'ManagedTemplate'
            $item.DesiredTemplateVersion | Should -Be 3
            $result[0].Counts.Current | Should -Be 1
            $result[0].Counts.Stale | Should -Be 0
        }

        It 'keeps a managed Stale relationship Stale and reports the version transition' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 2)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $managed.Id

            $item.RelationshipState | Should -BeExactly 'Stale'
            $item.CurrentRelationshipVersion | Should -Be 2
            $item.DesiredTemplateVersion | Should -Be 3
            $result[0].Counts.Stale | Should -Be 1
        }

        It 'keeps a managed Missing template Missing without inventing a relationship' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(New-DriftRelationship -Id 'rel-other' -PolicyId 'template-elsewhere' -Version 1)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $managed.Id

            $item.RelationshipState | Should -BeExactly 'Missing'
            $result[0].Counts.Missing | Should -Be 1
        }

        It 'derives the managed classification from the template object when the inventory entry omits it' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -ManagedTemplateStateMissing $true `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $managed.Id

            $item.RelationshipState | Should -BeExactly 'Current'
            $item.TemplateManagementState | Should -BeExactly 'ManagedTemplate'
        }
    }

    Context 'untracked templates are assessed instead of being collapsed' {
        It 'classifies a Current relationship to an untracked template as Current and never as OtherGroup or Orphan' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 2
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.RelationshipState | Should -BeExactly 'Current'
            $item.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
            $item.MaintenanceEligible | Should -BeTrue
            $item.MaintenanceState | Should -BeExactly 'Current'
            $result[0].Counts.OtherGroup | Should -Be 0
            $result[0].Counts.Orphan | Should -Be 0
            $result[0].Counts.Current | Should -Be 2
        }

        It 'classifies a Stale relationship to an untracked template as Stale and counts it exactly once' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.RelationshipState | Should -BeExactly 'Stale'
            $item.CurrentRelationshipVersion | Should -Be 1
            $item.DesiredTemplateVersion | Should -Be 2
            $item.MaintenanceState | Should -BeExactly 'Stale'
            $result[0].Counts.Stale | Should -Be 1
            $result[0].Counts.OtherGroup | Should -Be 0
            $result[0].Counts.Orphan | Should -Be 0
        }

        It 'never invents a Missing finding for an untracked template without a relationship' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3)

            @($result[0].Assessments | Where-Object { [string] $_.TemplateId -eq $untracked.Id }).Count | Should -Be 0
            $result[0].Counts.Missing | Should -Be 0
        }

        It 'matches the untracked template ID case-insensitively' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $script:DriftUntrackedTemplateId.ToUpperInvariant() -Version 1
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.RelationshipState | Should -BeExactly 'Stale'
            $result[0].Counts.Stale | Should -Be 1
        }

        It 'keeps the untracked template display name from the shared inventory' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.TemplateDisplayName | Should -BeExactly 'LAB-DirectoryReaders'
        }

        It 'keeps a managed template of another group as OtherGroup' {
            $managed = New-DriftTemplate -Version 3
            $otherGroup = New-DriftTemplate -Id '33333333-3333-3333-3333-333333333333' -DisplayName 'Atr-Tier0-01' -Version 1
            $script:DriftOtherGroup = $otherGroup
            $script:DriftManaged = $managed
            $script:DriftUntracked = $null
            $script:DriftRequests = @()
            $script:DriftManagedStateMissing = $false
            $script:DriftMembers = @(New-DriftMember)

            Mock Get-ManagedTemplate {
                $AllTemplate.Add([pscustomobject]@{
                        Id                      = $script:DriftManaged.Id
                        DisplayName             = $script:DriftManaged.DisplayName
                        Version                 = $script:DriftManaged.Version
                        TemplateManagementState = 'ManagedTemplate'
                    })
                $AllTemplate.Add([pscustomobject]@{
                        Id                      = $script:DriftOtherGroup.Id
                        DisplayName             = $script:DriftOtherGroup.DisplayName
                        Version                 = $script:DriftOtherGroup.Version
                        TemplateManagementState = 'ManagedTemplate'
                    })
                return $script:DriftManaged
            }
            Mock Get-GovernanceRequest { return @() }

            $parameters = @{
                MasterSession          = [pscustomobject]@{ TenantId = $script:DriftMasterId }
                GoverningTenantFqdn    = 'master.example.com'
                ConfigurationPath      = 'C:\Config\governanceRelationships.json'
                PrefetchedRelationship = @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-other-group' -PolicyId $otherGroup.Id -Version 1
                )
                PrefetchedMember       = @($script:DriftMembers)
            }
            $result = @(Invoke-GovernanceMaintenanceAssessment @parameters)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $otherGroup.Id

            $item.RelationshipState | Should -BeExactly 'OtherGroup'
            $result[0].Counts.OtherGroup | Should -Be 1
        }

        It 'keeps a truly missing template as Orphan' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-gone' -PolicyId '44444444-4444-4444-4444-444444444444' -Version 1
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId '44444444-4444-4444-4444-444444444444'

            $item.RelationshipState | Should -BeExactly 'Orphan'
            $result[0].Counts.Orphan | Should -Be 1
        }
    }

    Context 'safety of the shared eligibility contract' {
        It 'blocks an untracked relationship with duplicate active relationships instead of guessing' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked-1' -PolicyId $untracked.Id -Version 1
                    New-DriftRelationship -Id 'rel-untracked-2' -PolicyId $untracked.Id -Version 1
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.MaintenanceEligible | Should -BeFalse
            $item.MaintenanceState | Should -BeExactly 'Blocked'
            $item.MaintenanceBlockingReasonCodes | Should -Contain 'DuplicateActiveRelationships'
            $item.RelationshipState | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks an untracked relationship whose version is ahead of the template version' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 5
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.MaintenanceEligible | Should -BeFalse
            $item.MaintenanceBlockingReasonCodes | Should -Contain 'RelationshipVersionAhead'
            $item.RelationshipState | Should -BeExactly 'DataUnavailable'
        }

        It 'blocks an untracked relationship of an automatically created addOnTenant relationship' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1 -CreatedType 'addOnTenant'
                )

            # Automatisch erzeugte Beziehungen erreichen die Bewertung nicht; sie bleiben unverändert und unsichtbar.
            @($result[0].Assessments | Where-Object { [string] $_.TemplateId -eq $untracked.Id }).Count | Should -Be 0
            $result[0].Counts.Orphan | Should -Be 0
            $result[0].Counts.OtherGroup | Should -Be 0
        }

        It 'blocks an untracked relationship whose governed tenant does not match the Member' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1 -GovernedTenantId '99999999-9999-9999-9999-999999999999'
                )

            # Die Beziehung gehört zu einem anderen Tenant und wird deshalb gar nicht erst diesem Member zugeordnet.
            @($result[0].Assessments | Where-Object { [string] $_.TemplateId -eq $untracked.Id }).Count | Should -Be 0
        }

        It 'reports an ambiguous Member configuration instead of assigning the first group' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $ambiguousMember = New-DriftMember
            $ambiguousMember | Add-Member -NotePropertyName 'ConfigurationState' -NotePropertyValue 'AmbiguousMemberConfiguration' -Force
            $ambiguousMember | Add-Member -NotePropertyName 'ConfigurationResolved' -NotePropertyValue $false -Force
            $ambiguousMember | Add-Member -NotePropertyName 'ConfigurationError' -NotePropertyValue 'Der Member steht in mehreren Tenant-Gruppen.' -Force

            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Member @($ambiguousMember) `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $untracked.Id

            $item.MaintenanceEligible | Should -BeFalse
            $item.MaintenanceBlockingReasonCodes | Should -Contain 'MemberConfigurationAmbiguous'
            $item.RelationshipState | Should -BeExactly 'DataUnavailable'
        }
    }

    Context 'option 5 executes an untracked template update through the same lifecycle' {
        It 'plans an untracked Stale relationship as an executable Stale update' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $untrackedItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $untracked.Id })[0]

            $untrackedItem.State | Should -BeExactly 'Stale_NoRequest'
            $untrackedItem.Action | Should -BeExactly 'CreateRequest'
            $untrackedItem.CreationStatus | Should -BeExactly 'Planned'
            $untrackedItem.AcceptanceStatus | Should -BeExactly 'NotAttempted'
            $untrackedItem.DesiredVersion | Should -Be 2
            $untrackedItem.InitialRelationshipState | Should -BeExactly 'Stale'
            $plan[0].UpdatesRequired | Should -Be 1
            $plan[0].BlockedItems | Should -Be 0
        }

        It 'no longer defines a deferred maintenance state' {
            $script:MaintenanceActionableStates | Should -Not -Contain 'DeferredMaintenance'
            $script:MaintenanceNewRequestStates | Should -Not -Contain 'DeferredMaintenance'
            $script:MaintenancePendingRequestStates | Should -Not -Contain 'DeferredMaintenance'
            $script:MaintenanceBlockedStates | Should -Not -Contain 'DeferredMaintenance'
            $script:MaintenanceFailedStates | Should -Not -Contain 'DeferredMaintenance'
            $script:MaintenanceExcludedStates | Should -Not -Contain 'DeferredMaintenance'
            Get-Variable -Name 'MaintenanceDeferredStates' -Scope Script -ErrorAction SilentlyContinue |
                Should -BeNullOrEmpty
        }

        It 'presents an untracked Stale item as a normal request-creation category' {
            $item = [pscustomobject]@{
                State                    = 'Stale_NoRequest'
                Action                   = 'CreateRequest'
                Reason                   = 'Für die Stale-Beziehung besteht kein gültiger Pending Request.'
                InitialRelationshipState = 'Stale'
                InitialRequestState      = 'None'
                CreationStatus           = 'Planned'
                AcceptanceDecision       = 'None'
                AcceptanceStatus         = 'NotAttempted'
            }

            $presentation = Get-GovernanceMaintenanceUpdateItemPresentation -Item $item

            $presentation.Category | Should -BeExactly 'Request neu erforderlich'
            $presentation.Blocked | Should -BeFalse
        }

        It 'keeps a managed Stale relationship executable so option 5 behavior is unchanged' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 2)

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $item = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $managed.Id })[0]

            $item.State | Should -BeExactly 'Stale_NoRequest'
            $item.Action | Should -BeExactly 'CreateRequest'
            $plan[0].UpdatesRequired | Should -Be 1
        }

        It 'uses the identical plan state for a managed and an untracked Stale relationship' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 2
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $managedItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $managed.Id })[0]
            $untrackedItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $untracked.Id })[0]

            $untrackedItem.State | Should -BeExactly $managedItem.State
            $untrackedItem.Action | Should -BeExactly $managedItem.Action
            $untrackedItem.CreationStatus | Should -BeExactly $managedItem.CreationStatus
            $plan[0].UpdatesRequired | Should -Be 2
        }

        It 'keeps the plan consistent with an executable untracked item' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )
            $consistency = Test-GovernanceMaintenanceUpdatePlanConsistency -MemberPlan $plan

            $consistency.Consistent | Should -BeTrue
        }

        It 'never plans an untracked template without a relationship as Missing' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3)

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $untracked.Id }).Count | Should -Be 0
            $plan[0].UpdatesRequired | Should -Be 0
            $result[0].Counts.Missing | Should -Be 0
        }

        It 'keeps an untracked Current relationship without any update' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 2
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $untrackedItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $untracked.Id })[0]

            $untrackedItem.State | Should -BeExactly 'Current'
            $untrackedItem.Action | Should -BeExactly 'NoUpdate'
            $plan[0].UpdatesRequired | Should -Be 0
        }

        It 'blocks an untracked Stale relationship with duplicate active relationships' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked-1' -PolicyId $untracked.Id -Version 1
                    New-DriftRelationship -Id 'rel-untracked-2' -PolicyId $untracked.Id -Version 1
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $untrackedItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $untracked.Id })[0]

            $untrackedItem.State | Should -BeExactly 'DataUnavailable'
            $untrackedItem.Action | Should -BeExactly 'NoUpdate'
            $plan[0].UpdatesRequired | Should -Be 0
            $plan[0].BlockedItems | Should -Be 1
        }

        It 'blocks an untracked Stale relationship whose version is ahead of the template version' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 5
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $untrackedItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq $untracked.Id })[0]

            $untrackedItem.State | Should -BeExactly 'DataUnavailable'
            $plan[0].UpdatesRequired | Should -Be 0
            $plan[0].BlockedItems | Should -Be 1
        }

        It 'keeps a truly missing template as an Orphan cleanup finding and never as an update' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-gone' -PolicyId '44444444-4444-4444-4444-444444444444' -Version 1
                )

            $plan = @(
                New-GovernanceMaintenanceUpdatePlan `
                    -Assessment $result `
                    -ConfiguredMember @(New-DriftMember) `
                    -MasterTenantId $script:DriftMasterId
            )

            $orphanItem = @($plan[0].Items | Where-Object { [string] $_.TemplateId -eq '44444444-4444-4444-4444-444444444444' })[0]

            $orphanItem.State | Should -BeExactly 'CleanupOnly'
            $orphanItem.Action | Should -BeExactly 'NoUpdate'
            $plan[0].UpdatesRequired | Should -Be 0
        }
    }


    Context 'option 4 presentation of untracked findings' {
        BeforeAll {
            function New-DriftPresentationMember {
                param(
                    [string] $Name = 'Member002',
                    [string] $Fqdn = 'm365x61557987.onmicrosoft.com',
                    [string] $TenantId = 'id-2',
                    [hashtable] $Counts = @{},
                    [object[]] $Assessments = @()
                )

                $counterValues = @{
                    Current                = 0
                    Missing                = 0
                    Stale                  = 0
                    PendingRequest         = 0
                    Orphan                 = 0
                    Empty                  = 0
                    OtherGroup             = 0
                    DuplicateRelationships = 0
                    DuplicateRequests      = 0
                    UnknownRequest         = 0
                    DataUnavailable        = 0
                }

                foreach ($key in @($Counts.Keys)) {
                    $counterValues[$key] = [int] $Counts[$key]
                }

                return [pscustomobject]@{
                    MemberName       = $Name
                    MemberTenantFqdn = $Fqdn
                    MemberTenantId   = $TenantId
                    AssessmentState  = 'Maintenance'
                    Counts           = [pscustomobject] $counterValues
                    Assessments      = @($Assessments)
                    Error            = ''
                }
            }

            function New-DriftPresentationAssessment {
                param(
                    [string] $TemplateName,
                    [string] $TemplateId,
                    [string] $RelationshipState,
                    [string] $TemplateManagementState = '',
                    [object] $CurrentVersion = $null,
                    [object] $DesiredVersion = $null,
                    [object] $MaintenanceEligible = $null,
                    [string] $MaintenanceState = '',
                    [object[]] $RelationshipIds = @()
                )

                return [pscustomobject]@{
                    TemplateDisplayName        = $TemplateName
                    TemplateId                 = $TemplateId
                    RelationshipState          = $RelationshipState
                    RequestState               = 'None'
                    CurrentRelationshipVersion = $CurrentVersion
                    DesiredTemplateVersion     = $DesiredVersion
                    RelationshipIds            = [string[]] @($RelationshipIds)
                    RequestIds                 = [string[]] @()
                    PendingRequestIds          = [string[]] @()
                    ClassificationReason       = ''
                    TemplateEmpty              = $false
                    DuplicateActiveRelationships = $false
                    DuplicatePendingRequests   = $false
                    TemplateManagementState    = $TemplateManagementState
                    MaintenanceEligible        = $MaintenanceEligible
                    MaintenanceState           = $MaintenanceState
                    MaintenanceBlockingReasons = [string[]] @()
                    MaintenanceBlockingReasonCodes = [string[]] @()
                }
            }
        }

        BeforeEach {
            $script:ConsoleWidthOverride = 120
        }

        It 'shows the untracked Stale finding in the compact report without a deferred hint' {
            $results = @(
                New-DriftPresentationMember -Counts @{ Current = 1; Stale = 1 } -Assessments @(
                    New-DriftPresentationAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-managed' -RelationshipState 'Current' -TemplateManagementState 'ManagedTemplate' -DesiredVersion 3
                    New-DriftPresentationAssessment -TemplateName 'LAB-DirectoryReaders' -TemplateId 'tpl-lab' -RelationshipState 'Stale' -TemplateManagementState 'UntrackedTemplate' -CurrentVersion 1 -DesiredVersion 2 -MaintenanceEligible $true -MaintenanceState 'Stale'
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $lines = @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() })
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Current: 1 | Missing: 0 | Stale: 1'
            $joined | Should -Match 'LAB-DirectoryReaders \| v1 (?:->|.) v2'
            $joined | Should -Not -Match 'noch nicht aktualisiert'
            $joined | Should -Not -Match 'Keine Abweichungen festgestellt'
        }

        It 'omits any deferred hint when no untracked finding exists' {
            $results = @(
                New-DriftPresentationMember -Counts @{ Current = 3 } -Assessments @(
                    New-DriftPresentationAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-managed' -RelationshipState 'Current' -TemplateManagementState 'ManagedTemplate' -DesiredVersion 3
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() }) -join [Environment]::NewLine

            $joined | Should -Not -Match 'Nicht nachverfolgte Templates'
            $joined | Should -Match 'Keine Abweichungen festgestellt'
        }

        It 'does not claim no deviations when only an untracked Current finding exists' {
            $results = @(
                New-DriftPresentationMember -Counts @{ Current = 1 } -Assessments @(
                    New-DriftPresentationAssessment -TemplateName 'LAB-DirectoryReaders' -TemplateId 'tpl-lab' -RelationshipState 'Current' -TemplateManagementState 'UntrackedTemplate' -DesiredVersion 2 -MaintenanceEligible $true -MaintenanceState 'Current'
                )
            )

            $captured = @(Write-GovernanceMaintenanceAssessmentSummary -Result $results *>&1)
            $joined = @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() }) -join [Environment]::NewLine

            $joined | Should -Match 'Keine Abweichungen festgestellt'
            $joined | Should -Not -Match 'Nicht nachverfolgte Templates'
        }

        It 'shows the independent template classification in the option 4 details' {
            $results = @(
                New-DriftPresentationMember -Counts @{ Current = 1; Stale = 1 } -Assessments @(
                    New-DriftPresentationAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-managed' -RelationshipState 'Current' -TemplateManagementState 'ManagedTemplate' -DesiredVersion 3
                    New-DriftPresentationAssessment -TemplateName 'LAB-DirectoryReaders' -TemplateId 'tpl-lab' -RelationshipState 'Stale' -TemplateManagementState 'UntrackedTemplate' -CurrentVersion 1 -DesiredVersion 2 -MaintenanceEligible $true -MaintenanceState 'Stale' -RelationshipIds @('rel-lab')
                )
            )

            $captured = @(Write-GovernanceComparisonDetails -Result $results *>&1)
            $lines = @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() })
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Template-Klassifikation: UntrackedTemplate'
            $lines | Should -Contain 'Wartungszulässig: Ja'
            $lines | Should -Contain 'Ausführung über [5]: Gleicher Wartungslebenszyklus'
            $joined | Should -Match 'LAB-DirectoryReaders \| v1 (?:->|.) v2 \| Stale'
            $lines | Should -Contain 'Beziehung-ID: rel-lab'
        }

        It 'keeps the complete counter model available in the option 4 details' {
            $results = @(
                New-DriftPresentationMember -Counts @{ Current = 1; Stale = 1; Orphan = 1; OtherGroup = 1 } -Assessments @(
                    New-DriftPresentationAssessment -TemplateName 'Bnk-Tier0-01' -TemplateId 'tpl-managed' -RelationshipState 'Current' -TemplateManagementState 'ManagedTemplate' -DesiredVersion 3
                    New-DriftPresentationAssessment -TemplateName 'LAB-DirectoryReaders' -TemplateId 'tpl-lab' -RelationshipState 'Stale' -TemplateManagementState 'UntrackedTemplate' -CurrentVersion 1 -DesiredVersion 2 -MaintenanceEligible $true -MaintenanceState 'Stale'
                )
            )

            $captured = @(Write-GovernanceComparisonDetails -Result $results *>&1)
            $counters = @(Get-CounterItem @(Get-CapturedConsoleLines -Output $captured | ForEach-Object { $_.Trim() }))

            $counters | Should -Contain 'Current: 1'
            $counters | Should -Contain 'Stale: 1'
            $counters | Should -Contain 'Orphan: 1'
            $counters | Should -Contain 'OtherGroup: 1'
        }
    }

    Context 'structured results stay additive only' {
        It 'adds only the approved fields to the assessment item' {
            $managed = New-DriftTemplate -Version 3
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -Relationship @(New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $managed.Id
            $names = @($item.PSObject.Properties.Name)

            foreach ($approved in @(
                    'TemplateManagementState'
                    'MaintenanceEligible'
                    'MaintenanceState'
                    'MaintenanceBlockingReasons'
                    'MaintenanceBlockingReasonCodes'
                )) {
                $names | Should -Contain $approved
            }

            foreach ($existing in @(
                    'MemberName'
                    'MemberTenantFqdn'
                    'MemberTenantId'
                    'TemplateId'
                    'TemplateDisplayName'
                    'DesiredTemplateVersion'
                    'RelationshipState'
                    'RequestState'
                    'RelationshipIds'
                    'ActiveRelationshipCount'
                    'SelectedRelationshipId'
                    'CurrentRelationshipVersion'
                    'RequestIds'
                    'PendingRequestIds'
                    'PendingRequestCount'
                    'DuplicateActiveRelationships'
                    'DuplicatePendingRequests'
                    'AssignmentDataAvailable'
                    'TemplateDataAvailable'
                    'TemplateEmpty'
                    'ActionRequired'
                    'ClassificationReason'
                    'Diagnostics'
                    'Template'
                    'Relationships'
                    'Requests'
                )) {
                $names | Should -Contain $existing
            }
        }

        It 'keeps the existing comparison counters unchanged' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $result = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            $countNames = @($result[0].Counts.PSObject.Properties.Name)

            $countNames | Should -Be @(
                'Current'
                'Missing'
                'Stale'
                'PendingRequest'
                'Orphan'
                'Empty'
                'OtherGroup'
                'DuplicateRelationships'
                'DuplicateRequests'
                'UnknownRequest'
                'DataUnavailable'
            )
        }

        It 'keeps the original relationship object reachable through the assessment' {
            $managed = New-DriftTemplate -Version 3
            $relationship = New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
            $result = Invoke-DriftAssessment -ManagedTemplate $managed -Relationship @($relationship)

            $item = Get-DriftAssessmentItem -Result $result -TemplateId $managed.Id

            [object]::ReferenceEquals(@($item.Relationships)[0], $relationship) | Should -BeTrue
        }
    }

    Context 'read-only and single-read guarantees' {
        It 'reads relationships and templates exactly once for one Member' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            $null = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            Should -Invoke Get-ManagedTemplate -Times 1 -Exactly
            Should -Invoke Get-AllGovernanceRelationship -Times 0 -Exactly
        }

        It 'never calls a Graph write, request creation or acceptance from the assessment' {
            $managed = New-DriftTemplate -Version 3
            $untracked = New-DriftTemplate -Id $script:DriftUntrackedTemplateId -DisplayName 'LAB-DirectoryReaders' -Version 2
            Mock Invoke-MgGraphRequest { throw 'Das Assessment darf keinen Graph-Aufruf auslösen.' }
            Mock New-GovernanceRequest { throw 'Das Assessment darf keinen Request anlegen.' }
            Mock Invoke-GovernanceMaintenanceRequestCreation { throw 'Das Assessment darf keine Request-Erstellung starten.' }

            $null = Invoke-DriftAssessment `
                -ManagedTemplate $managed `
                -UntrackedTemplate $untracked `
                -Relationship @(
                    New-DriftRelationship -Id 'rel-managed' -PolicyId $managed.Id -Version 3
                    New-DriftRelationship -Id 'rel-untracked' -PolicyId $untracked.Id -Version 1
                )

            Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly
            Should -Invoke New-GovernanceRequest -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceMaintenanceRequestCreation -Times 0 -Exactly
        }
    }
}

Describe 'Template deployment selection in option 2 (task 4)' {
    BeforeAll {
        function New-DeploymentInventoryEntry {
            param(
                [string] $Id,
                [string] $DisplayName,
                [string] $State = 'UntrackedTemplate',
                [object] $Version = 1,
                [int] $RoleCount = 1,
                [int] $ApplicationCount = 0,
                [bool] $RoleAssignmentsAvailable = $true,
                [bool] $ApplicationAssignmentsAvailable = $true
            )

            return [pscustomobject]@{
                Id                              = $Id
                DisplayName                     = $DisplayName
                Description                     = 'Test'
                Version                         = $Version
                Tier                            = $null
                Part                            = $null
                RoleCount                       = $RoleCount
                ApplicationCount                = $ApplicationCount
                RoleAssignmentsAvailable        = $RoleAssignmentsAvailable
                RoleAssignmentsState            = 'Available'
                RoleAssignmentsIssue            = ''
                ApplicationAssignmentsAvailable = $ApplicationAssignmentsAvailable
                ApplicationAssignmentsState     = 'Available'
                ApplicationAssignmentsIssue     = ''
                delegatedAdministrationRoleAssignments = @()
                multiTenantApplicationsToProvision     = @()
                OriginalObject                  = $null
                TemplateManagementState         = $State
                ManagedPrefix                   = ''
                ManagedGroup                    = ''
            }
        }

        # Das bestätigte Live-Inventar: drei verwaltete, drei nicht nachverfolgte und die Systemvorlage.
        function New-ConfirmedInventory {
            return @(
                (New-DeploymentInventoryEntry -Id 'bnk-tier0-id' -DisplayName 'Bnk-Tier0-01' -State 'ManagedTemplate' -Version 2)
                (New-DeploymentInventoryEntry -Id 'bnk-tier1-id' -DisplayName 'Bnk-Tier1-01' -State 'ManagedTemplate' -Version 3)
                (New-DeploymentInventoryEntry -Id 'bnk-tier3-id' -DisplayName 'Bnk-Tier3-01' -State 'ManagedTemplate' -Version 1)
                (New-DeploymentInventoryEntry -Id 'e403fe2e-18cb-4e2e-b8d5-c9888e0f8d57' -DisplayName 'App-Tier1-Demo-AppTemplate-01' -Version 2)
                (New-DeploymentInventoryEntry -Id 'add3c948-da6c-44d0-ba18-92d1c896c95c' -DisplayName 'LAB-DirectoryReaders' -Version 1)
                (New-DeploymentInventoryEntry -Id 'nikita-app-id' -DisplayName "Nikita's App" -Version 1)
                (New-DeploymentInventoryEntry -Id 'default' -DisplayName 'Default' -State 'DefaultTemplate' -Version 1)
            )
        }

        function New-DeploymentHostUi {
            param([string[]] $Answer = @())

            $queue = [System.Collections.Generic.Queue[string]]::new()

            foreach ($entry in @($Answer)) {
                $queue.Enqueue([string] $entry)
            }

            $ui = [pscustomobject]@{ Remaining = $queue }
            $ui | Add-Member -MemberType ScriptMethod -Name ReadLine -Value {
                if ($script:DeploymentUiQueue.Count -gt 0) {
                    return $script:DeploymentUiQueue.Dequeue()
                }

                return $null
            }

            $script:DeploymentUiQueue = $queue
            return $ui
        }

        function Get-DeploymentLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }
    }

    BeforeEach {
        $script:ConsoleWidthOverride = 120
    }

    Context 'candidate resolution' {
        It 'offers exactly the three confirmed UntrackedTemplate entries' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)

            $candidate.Selectable.Count | Should -Be 3
            @($candidate.Selectable | ForEach-Object { $_.DisplayName }) | Should -Be @(
                'App-Tier1-Demo-AppTemplate-01'
                'LAB-DirectoryReaders'
                "Nikita's App"
            )
            @($candidate.Selectable | ForEach-Object { $_.TemplateManagementState }) |
                Should -Be @('UntrackedTemplate', 'UntrackedTemplate', 'UntrackedTemplate')
        }

        It 'excludes the DefaultTemplate from selection' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)

            @($candidate.Selectable | Where-Object { [string] $_.TemplateId -eq 'default' }).Count | Should -Be 0
            @($candidate.Unavailable | Where-Object { [string] $_.TemplateId -eq 'default' }).Count | Should -Be 1
        }

        It 'excludes managed templates from selection without hiding them' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)

            @($candidate.Selectable | Where-Object { [string] $_.TemplateManagementState -eq 'ManagedTemplate' }).Count |
                Should -Be 0
            @($candidate.Unavailable | Where-Object { [string] $_.TemplateManagementState -eq 'ManagedTemplate' }).Count |
                Should -Be 3
        }

        It 'never silently omits an unsafe UntrackedTemplate entry' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'ok-id' -DisplayName 'OK-Template')
                (New-DeploymentInventoryEntry -Id 'no-version-id' -DisplayName 'No-Version' -Version $null)
                (New-DeploymentInventoryEntry -Id '' -DisplayName 'No-Id')
                (New-DeploymentInventoryEntry -Id 'no-assign-id' -DisplayName 'No-Assignments' -RoleAssignmentsAvailable $false)
                (New-DeploymentInventoryEntry -Id 'no-app-id' -DisplayName 'No-Apps' -ApplicationAssignmentsAvailable $false)
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 1
            $candidate.Unavailable.Count | Should -Be 4
            @($candidate.Unavailable | ForEach-Object { $_.Reason }) | Should -Not -Contain ''
        }

        It 'blocks a malformed managed template' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'malformed-id' -DisplayName 'Bnk-Tier9-99' -State 'MalformedManagedTemplate')
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 0
            $candidate.Unavailable[0].Reason | Should -Match 'Fehlerhafte Template-Daten'
        }

        It 'blocks unknown template data' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'unknown-id' -DisplayName 'Weird' -State 'UnknownTemplateData')
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 0
            $candidate.Unavailable[0].Reason | Should -Match 'Unbekannte Template-Daten'
        }

        It 'blocks an invalid template ID' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'invalid id with spaces!' -DisplayName 'Broken' -State 'UntrackedTemplate')
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 0
            $candidate.Unavailable[0].Reason | Should -Match 'Keine gültige Template-ID'
        }

        It 'blocks an unreadable version' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'no-version-id' -DisplayName 'No-Version' -Version $null)
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 0
            $candidate.Unavailable[0].Reason | Should -Match 'Version ist nicht lesbar'
        }

        It 'blocks unavailable assignment data' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'no-assign-id' -DisplayName 'No-Assignments' -RoleAssignmentsAvailable $false)
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 0
            $candidate.Unavailable[0].Reason | Should -Match 'Zuweisungen sind nicht verfügbar'
        }

        It 'blocks a duplicate template ID instead of guessing' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'dup-id' -DisplayName 'First')
                (New-DeploymentInventoryEntry -Id 'dup-id' -DisplayName 'Second')
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 1
            $candidate.Unavailable.Count | Should -Be 1
            $candidate.Unavailable[0].Reason | Should -Match 'Doppelte Template-ID'
        }

        It 'keeps the exact template ID, version and assignment counts on every candidate' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $lab = @($candidate.Selectable | Where-Object { $_.DisplayName -eq 'LAB-DirectoryReaders' })[0]

            $lab.TemplateId | Should -BeExactly 'add3c948-da6c-44d0-ba18-92d1c896c95c'
            $lab.Version | Should -Be 1
            $lab.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
            $lab.RoleCount | Should -Be 1
            $lab.ApplicationCount | Should -Be 0
            [object]::ReferenceEquals(
                $lab.Template,
                @((New-ConfirmedInventory) | Where-Object { $_.DisplayName -eq 'LAB-DirectoryReaders' })[0]
            ) | Should -BeFalse
        }

        It 'does not confuse two templates that share a display name' {
            $inventory = @(
                (New-DeploymentInventoryEntry -Id 'first-id' -DisplayName 'Same Name' -Version 1)
                (New-DeploymentInventoryEntry -Id 'second-id' -DisplayName 'Same Name' -Version 2)
            )
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template $inventory

            $candidate.Selectable.Count | Should -Be 2
            @($candidate.Selectable | ForEach-Object { $_.TemplateId }) | Should -Be @('first-id', 'second-id')
        }
    }

    Context 'selection screen' {
        It 'renders numbered UntrackedTemplate entries and the unavailable section' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $captured = @(Write-GovernanceTemplateDeploymentSelection -Candidate $candidate *>&1)
            $lines = @(Get-DeploymentLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'TEMPLATE BEREITSTELLEN'
            $lines | Should -Contain 'NICHT NACHVERFOLGTE TEMPLATES'
            $joined | Should -Match '\[1\] App-Tier1-Demo-AppTemplate-01\s+\| v2'
            $joined | Should -Match '\[2\] LAB-DirectoryReaders\s+\| v1'
            $joined | Should -Match '\[3\] Nikita''s App\s+\| v1'
            $lines | Should -Contain 'NICHT AUSWÄHLBAR'
            $lines | Should -Contain '[H] Zurück'
        }

        It 'never assigns a number to an unavailable entry' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $captured = @(Write-GovernanceTemplateDeploymentSelection -Candidate $candidate *>&1)
            $lines = @(Get-DeploymentLine -Output $captured)

            @($lines | Where-Object { $_ -match '^\[\d+\] .*Bnk-Tier' }).Count | Should -Be 0
            @($lines | Where-Object { $_ -match '^\[\d+\] .*Default' }).Count | Should -Be 0
        }

        It 'reports an empty selection list without inventing entries' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template @(
                (New-DeploymentInventoryEntry -Id 'default' -DisplayName 'Default' -State 'DefaultTemplate')
            )
            $captured = @(Write-GovernanceTemplateDeploymentSelection -Candidate $candidate *>&1)
            $joined = @(Get-DeploymentLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'Keine bereitstellbaren nicht nachverfolgten Templates'
            $joined | Should -Not -Match '\[1\]'
        }
    }

    Context 'selection result' {
        It 'shows the exact identity of the selected template' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $lab = @($candidate.Selectable | Where-Object { $_.DisplayName -eq 'LAB-DirectoryReaders' })[0]
            $captured = @(Write-GovernanceTemplateDeploymentSelectionResult -Selection $lab *>&1)
            $lines = @(Get-DeploymentLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'TEMPLATE AUSGEWÄHLT'
            $lines | Should -Contain 'Template: LAB-DirectoryReaders'
            $lines | Should -Contain 'Version: 1'
            $lines | Should -Contain 'Template-ID: add3c948-da6c-44d0-ba18-92d1c896c95c'
            $lines | Should -Contain 'Klassifikation: UntrackedTemplate'
            $joined | Should -Match 'Zielauswahl und Bereitstellung werden in einer späteren Aufgabe implementiert'
            $lines | Should -Contain '[Z] Zurück zur Template-Auswahl'
            $lines | Should -Contain '[H] Hauptmenü'
        }

        It 'never claims that a relationship was created' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $captured = @(Write-GovernanceTemplateDeploymentSelectionResult -Selection $candidate.Selectable[0] *>&1)
            $joined = @(Get-DeploymentLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Not -Match 'Beziehung erstellt'
            $joined | Should -Not -Match 'bereitgestellt'
            $joined | Should -Not -Match 'Request angelegt'
        }
    }

    Context 'selection input' {
        It 'resolves a valid number to the exact template ID' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $ui = New-DeploymentHostUi -Answer @('2')
            $result = Read-GovernanceTemplateDeploymentSelection -Candidate $candidate -HostUi $ui

            $result.Decision | Should -BeExactly 'Selected'
            $result.Selection.TemplateId | Should -BeExactly 'add3c948-da6c-44d0-ba18-92d1c896c95c'
        }

        It 'rejects an invalid number and repeats the prompt' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $ui = New-DeploymentHostUi -Answer @('99', '1')
            $captured = @(Read-GovernanceTemplateDeploymentSelection -Candidate $candidate -HostUi $ui *>&1)
            $result = @($captured | Where-Object { $null -ne $_.PSObject.Properties['Decision'] })[0]
            $joined = @(Get-DeploymentLine -Output $captured) -join [Environment]::NewLine

            $result.Decision | Should -BeExactly 'Selected'
            $result.Selection.TemplateId | Should -BeExactly 'e403fe2e-18cb-4e2e-b8d5-c9888e0f8d57'
            $joined | Should -Match 'Bitte eine Nummer zwischen 1 und 3'
        }

        It 'rejects a non-numeric answer' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $ui = New-DeploymentHostUi -Answer @('abc', '3')
            $captured = @(Read-GovernanceTemplateDeploymentSelection -Candidate $candidate -HostUi $ui *>&1)
            $result = @($captured | Where-Object { $null -ne $_.PSObject.Properties['Decision'] })[0]

            $result.Decision | Should -BeExactly 'Selected'
            $result.Selection.TemplateId | Should -BeExactly 'nikita-app-id'
        }

        It 'does not select a template on empty input' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $ui = New-DeploymentHostUi -Answer @('')
            $result = Read-GovernanceTemplateDeploymentSelection -Candidate $candidate -HostUi $ui

            $result.Decision | Should -BeExactly 'Back'
            $result.Selection | Should -BeNullOrEmpty
        }

        It 'returns to the completion screen on H' {
            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $ui = New-DeploymentHostUi -Answer @('H')
            $result = Read-GovernanceTemplateDeploymentSelection -Candidate $candidate -HostUi $ui

            $result.Decision | Should -BeExactly 'Back'
            $result.Selection | Should -BeNullOrEmpty
        }
    }

    Context 'completion screen integration' {
        It 'offers [B] for visible option 2 when the inventory is supplied' {
            $inventory = New-ConfirmedInventory
            $ui = New-DeploymentHostUi -Answer @('H')
            $captured = @(
                Show-GovernanceOperationCompletion `
                    -OperationName 'Governance Policy Templates anzeigen' `
                    -Outcome 'Erfolgreich' `
                    -Summary @([pscustomobject]@{ Label = 'Templates gefunden'; Count = 7; Optional = $false }) `
                    -Selection '2' `
                    -DeploymentTemplate $inventory `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-DeploymentLine -Output $captured)

            $lines | Should -Contain '[B] Template bereitstellen'
            $lines | Should -Contain '[D] Ausgabedetails'
            $lines | Should -Contain '[H] Hauptmenü'
        }

        It 'does not offer [B] for option 2 without a supplied inventory' {
            $ui = New-DeploymentHostUi -Answer @('H')
            $captured = @(
                Show-GovernanceOperationCompletion `
                    -OperationName 'Governance Policy Templates anzeigen' `
                    -Outcome 'Erfolgreich' `
                    -Selection '2' `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-DeploymentLine -Output $captured)

            $lines | Should -Not -Contain '[B] Template bereitstellen'
            $lines | Should -Contain '[D] Ausgabedetails'
        }

        It 'does not offer [B] for any other visible option' {
            foreach ($selection in @('1', '3', '4', '5', '6')) {
                $ui = New-DeploymentHostUi -Answer @('H')
                $captured = @(
                    Show-GovernanceOperationCompletion `
                        -OperationName 'Test' `
                        -Outcome 'Erfolgreich' `
                        -Selection $selection `
                        -DeploymentTemplate (New-ConfirmedInventory) `
                        -HostUi $ui *>&1
                )
                $lines = @(Get-DeploymentLine -Output $captured)

                $lines | Should -Not -Contain '[B] Template bereitstellen' -Because "Option $selection must not offer [B]"
            }
        }

        It 'opens the selection screen on B and returns to the completion screen' {
            $inventory = New-ConfirmedInventory
            $ui = New-DeploymentHostUi -Answer @('B', 'H', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion `
                    -OperationName 'Governance Policy Templates anzeigen' `
                    -Outcome 'Erfolgreich' `
                    -Selection '2' `
                    -DeploymentTemplate $inventory `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-DeploymentLine -Output $captured)

            $lines | Should -Contain 'TEMPLATE BEREITSTELLEN'
            # Der Abschlussblock erscheint nach der Rückkehr erneut mit denselben Angaben.
            @($lines | Where-Object { $_ -eq 'AUSGABE ABGESCHLOSSEN' }).Count | Should -Be 2
        }

        It 'keeps [D] Ausgabedetails available next to [B]' {
            $inventory = New-ConfirmedInventory
            $ui = New-DeploymentHostUi -Answer @('D', 'Z', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion `
                    -OperationName 'Governance Policy Templates anzeigen' `
                    -Outcome 'Erfolgreich' `
                    -Selection '2' `
                    -Result ([pscustomobject]@{ Output = $inventory }) `
                    -Context ([pscustomobject]@{ GoverningTenantFqdn = 'master.example.com'; Template = $inventory }) `
                    -DeploymentTemplate $inventory `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-DeploymentLine -Output $captured)

            $lines | Should -Contain '[D] Ausgabedetails'
            $lines | Should -Contain '[Z] Zurück zur Zusammenfassung'
        }

        It 'warns about the available actions when the answer is invalid' {
            $inventory = New-ConfirmedInventory
            $ui = New-DeploymentHostUi -Answer @('X', 'H')
            $captured = @(
                Show-GovernanceOperationCompletion `
                    -OperationName 'Governance Policy Templates anzeigen' `
                    -Outcome 'Erfolgreich' `
                    -Selection '2' `
                    -DeploymentTemplate $inventory `
                    -HostUi $ui *>&1
            )
            $joined = @(Get-DeploymentLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'Bitte \[B\] für die Template-Auswahl, \[D\] für die Ausgabedetails oder \[H\]'
        }
    }

    Context 'read-only guarantees' {
        It 'never calls Graph, authentication or PIM during candidate resolution and selection' {
            Mock Invoke-MgGraphRequest { throw 'Die Template-Auswahl darf keinen Graph-Aufruf auslösen.' }
            Mock Connect-AzureApiEngine { throw 'Die Template-Auswahl darf keine Anmeldung auslösen.' }
            Mock New-AzureApiEngine { throw 'Die Template-Auswahl darf keine Engine erzeugen.' }
            Mock Invoke-GovernanceToolkitScript { throw 'Die Template-Auswahl darf kein Skript erneut ausführen.' }

            $candidate = Get-GovernanceTemplateDeploymentCandidate -Template (New-ConfirmedInventory)
            $ui = New-DeploymentHostUi -Answer @('1', 'Z', 'H')
            $null = Show-GovernanceTemplateDeploymentSelection -Template (New-ConfirmedInventory) -HostUi $ui

            $candidate.Selectable.Count | Should -Be 3
            Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 0 -Exactly
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        }

        It 'never creates a request or mutates a relationship' {
            Mock New-GovernanceRequest { throw 'Die Template-Auswahl darf keinen Request anlegen.' }
            Mock Invoke-GovernanceMaintenanceRequestCreation { throw 'Die Template-Auswahl darf keine Request-Erstellung starten.' }
            Mock Invoke-GovernanceMaintenanceUpdate { throw 'Die Template-Auswahl darf Option [5] nicht aufrufen.' }
            Mock Invoke-GovernanceRelationshipComparison { throw 'Die Template-Auswahl darf keinen Vergleich starten.' }

            $ui = New-DeploymentHostUi -Answer @('2', 'H')
            $null = Show-GovernanceTemplateDeploymentSelection -Template (New-ConfirmedInventory) -HostUi $ui

            Should -Invoke New-GovernanceRequest -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceMaintenanceRequestCreation -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceMaintenanceUpdate -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceRelationshipComparison -Times 0 -Exactly
        }

        It 'keeps the structured inventory unchanged' {
            $inventory = New-ConfirmedInventory
            $before = @($inventory | ForEach-Object { "$($_.Id)|$($_.DisplayName)|$($_.Version)|$($_.TemplateManagementState)" })
            $ui = New-DeploymentHostUi -Answer @('1', 'Z', 'H')
            $null = Show-GovernanceTemplateDeploymentSelection -Template $inventory -HostUi $ui
            $after = @($inventory | ForEach-Object { "$($_.Id)|$($_.DisplayName)|$($_.Version)|$($_.TemplateManagementState)" })

            $after | Should -Be $before
        }

        It 'reuses the supplied inventory without reloading it' {
            Mock Get-GovernanceTemplateInventory { throw 'Das Inventar darf nicht erneut gelesen werden.' }
            Mock Get-ManagedTemplate { throw 'Das Inventar darf nicht erneut gelesen werden.' }

            $ui = New-DeploymentHostUi -Answer @('1', 'Z', '2', 'H')
            $null = Show-GovernanceTemplateDeploymentSelection -Template (New-ConfirmedInventory) -HostUi $ui

            Should -Invoke Get-GovernanceTemplateInventory -Times 0 -Exactly
            Should -Invoke Get-ManagedTemplate -Times 0 -Exactly
        }
    }

    Context 'normal inventory presentation is unchanged' {
        It 'keeps the option 2 inventory unnumbered' {
            $inventory = New-ConfirmedInventory
            $captured = @(
                Write-GovernanceTemplateList `
                    -GoverningTenantFqdn 'master.example.com' `
                    -Template $inventory `
                    -Scope All *>&1
            )
            $lines = @(Get-DeploymentLine -Output $captured)

            @($lines | Where-Object { $_ -match '^\[\d+\]' }).Count | Should -Be 0
            $lines | Should -Contain 'TEMPLATE-INVENTAR'
            $lines | Should -Contain 'NICHT NACHVERFOLGT'
        }
    }
}

Describe 'Template deployment target selection in option 2 (task 5)' {
    BeforeAll {
        function New-TargetMember {
            param(
                [string] $Name = 'Member002',
                [string] $Fqdn = 'member002.onmicrosoft.com',
                [string] $TenantId = '00000000-0000-0000-0000-0000000000b2',
                [string] $Group = 'tenantGroupBank',
                [string] $State = 'Configured',
                [bool] $Resolved = $true,
                [string] $Error = ''
            )

            return [pscustomobject]@{
                MemberName            = $Name
                MemberTenantFqdn      = $Fqdn
                TenantPrimaryDomain   = $Fqdn
                TenantId              = $TenantId
                MemberTenantId        = $TenantId
                Group                 = $Group
                Prefix                = 'Bnk'
                Groups                = @($Group)
                ConfigurationState    = $State
                ConfigurationResolved = $Resolved
                ConfigurationError    = $Error
            }
        }

        function New-TargetCandidate {
            param(
                [string] $TenantId,
                [string] $Status = 'AlreadyOnboarded'
            )

            return [pscustomobject]@{
                MemberName       = 'Member'
                MemberTenantFqdn = 'member.onmicrosoft.com'
                MemberTenantId   = $TenantId
                Status           = $Status
            }
        }

        function New-TargetGroup {
            param(
                [string] $Name = 'tenantGroupBank',
                [string] $Prefix = 'Bnk'
            )

            return [pscustomobject]@{
                Name    = $Name
                Prefix  = $Prefix
                Entries = @()
            }
        }

        function New-TargetTemplate {
            param(
                [string] $Id = 'add3c948-da6c-44d0-ba18-92d1c896c95c',
                [string] $Name = 'LAB-DirectoryReaders',
                [object] $Version = 1
            )

            return [pscustomobject]@{
                Template                = $null
                TemplateId              = $Id
                DisplayName             = $Name
                Version                 = $Version
                TemplateManagementState = 'UntrackedTemplate'
                RoleCount               = 1
                ApplicationCount        = 0
                Reason                  = ''
            }
        }

        function New-TargetHostUi {
            param([string[]] $Answer = @())

            $queue = [System.Collections.Generic.Queue[string]]::new()

            foreach ($entry in @($Answer)) {
                $queue.Enqueue([string] $entry)
            }

            $script:TargetUiQueue = $queue
            $ui = [pscustomobject]@{}
            $ui | Add-Member -MemberType ScriptMethod -Name ReadLine -Value {
                if ($script:TargetUiQueue.Count -gt 0) {
                    return $script:TargetUiQueue.Dequeue()
                }

                return $null
            }

            return $ui
        }

        function Get-TargetLine {
            param([object[]] $Output)

            return @(Get-CapturedConsoleLines -Output $Output | ForEach-Object { $_.Trim() })
        }

        # Standardwelt: zwei onboardete Bank-Member, ein onboardeter Inhouse-Member und drei ausgeschlossene Member.
        function New-TargetWorld {
            $members = @(
                (New-TargetMember -Name 'Member002' -Fqdn 'm365x61557987.onmicrosoft.com' -TenantId '00000000-0000-0000-0000-0000000000b2')
                (New-TargetMember -Name 'Member003' -Fqdn 'member003.onmicrosoft.com' -TenantId '00000000-0000-0000-0000-0000000000b3')
                (New-TargetMember -Name 'Member004' -Fqdn 'member004.onmicrosoft.com' -TenantId '00000000-0000-0000-0000-0000000000b4' -Group 'tenantGroupInhouse')
                (New-TargetMember -Name 'Ambiguous' -Fqdn 'amb.example.com' -TenantId '00000000-0000-0000-0000-0000000000b5' -State 'AmbiguousMemberConfiguration' -Resolved $false -Error 'Der Member steht in mehreren Tenant-Gruppen.')
                (New-TargetMember -Name 'Unresolved' -Fqdn 'unres.example.com' -TenantId '' -Resolved $false -Error 'Die Member-Identität ist nicht eindeutig aufgelöst.')
                (New-TargetMember -Name 'NotOnboarded' -Fqdn 'notonb.example.com' -TenantId '00000000-0000-0000-0000-0000000000b6')
            )
            $candidates = @(
                (New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000b2')
                (New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000b3')
                (New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000b4')
                (New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000b6' -Status 'NotOnboarded')
            )
            $groups = @(
                (New-TargetGroup -Name 'tenantGroupBank' -Prefix 'Bnk')
                (New-TargetGroup -Name 'tenantGroupInhouse' -Prefix 'Atr')
                (New-TargetGroup -Name 'tenantGroupResource' -Prefix 'Rss')
            )

            return [pscustomobject]@{
                Member    = $members
                Candidate = $candidates
                Group     = $groups
                Template  = New-TargetTemplate
            }
        }
    }

    BeforeEach {
        $script:ConsoleWidthOverride = 120
    }

    Context 'target member evaluation' {
        It 'marks a configured and onboarded Member as eligible' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $member002 = @($evaluated | Where-Object { $_.MemberName -eq 'Member002' })[0]

            $member002.Eligible | Should -BeTrue
            $member002.ExclusionCode | Should -BeExactly ''
            $member002.MemberTenantId | Should -BeExactly '00000000-0000-0000-0000-0000000000b2'
        }

        It 'excludes an ambiguous Member with its configuration reason' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $ambiguous = @($evaluated | Where-Object { $_.MemberName -eq 'Ambiguous' })[0]

            $ambiguous.Eligible | Should -BeFalse
            $ambiguous.ExclusionCode | Should -BeExactly 'MemberConfigurationAmbiguous'
            $ambiguous.ExclusionReason | Should -Match 'mehreren Tenant-Gruppen'
        }

        It 'excludes an unresolved Member' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $unresolved = @($evaluated | Where-Object { $_.MemberName -eq 'Unresolved' })[0]

            $unresolved.Eligible | Should -BeFalse
            $unresolved.ExclusionCode | Should -BeExactly 'MemberIdentityUnresolved'
        }

        It 'excludes a not-onboarded Member' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $notOnboarded = @($evaluated | Where-Object { $_.MemberName -eq 'NotOnboarded' })[0]

            $notOnboarded.Eligible | Should -BeFalse
            $notOnboarded.ExclusionCode | Should -BeExactly 'MemberNotOnboarded'
        }

        It 'excludes every Member as unverified when no onboarding state is supplied' {
            $world = New-TargetWorld
            $evaluated = @(Get-GovernanceTemplateDeploymentTargetMember -ConfiguredMember $world.Member)

            @($evaluated | Where-Object { $_.Eligible }).Count | Should -Be 0
            @($evaluated | Where-Object { $_.ExclusionCode -eq 'OnboardingStateUnverified' }).Count |
                Should -BeGreaterThan 0
        }

        It 'excludes a Member whose onboarding resolution failed' {
            $members = @(New-TargetMember -Name 'Failed' -TenantId '00000000-0000-0000-0000-0000000000b7')
            $candidates = @(New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000b7' -Status 'ResolutionFailed')
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $members `
                    -OnboardingCandidate $candidates
            )

            $evaluated[0].Eligible | Should -BeFalse
            $evaluated[0].ExclusionCode | Should -BeExactly 'OnboardingStateUnverified'
        }

        It 'excludes a Member whose Tenant ID is shared by two FQDNs' {
            $members = @(
                (New-TargetMember -Name 'First' -Fqdn 'first.example.com' -TenantId '00000000-0000-0000-0000-0000000000b8')
                (New-TargetMember -Name 'Second' -Fqdn 'second.example.com' -TenantId '00000000-0000-0000-0000-0000000000b8')
            )
            $candidates = @(New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000b8')
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $members `
                    -OnboardingCandidate $candidates
            )

            @($evaluated | Where-Object { $_.Eligible }).Count | Should -Be 0
            @($evaluated | Where-Object { $_.ExclusionCode -eq 'MemberIdentityUnresolved' }).Count | Should -Be 2
        }

        It 'never removes an excluded Member from the evaluation result' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )

            $evaluated.Count | Should -Be $world.Member.Count
        }
    }

    Context 'target contract' {
        It 'resolves a single Member to its exact Tenant ID' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'SingleMember' `
                -SelectedMemberTenantId '00000000-0000-0000-0000-0000000000b2' `
                -Member $evaluated

            $target.DeploymentScope | Should -BeExactly 'SingleMember'
            $target.SelectedTenantGroup | Should -BeExactly ''
            $target.TargetMemberTenantIds | Should -Be @('00000000-0000-0000-0000-0000000000b2')
            $target.EligibleMembers.Count | Should -Be 1
            $target.ExcludedMembers.Count | Should -Be 0
        }

        It 'resolves a Tenant group to all eligible Members of that group only' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupBank' `
                -Member $evaluated

            $target.DeploymentScope | Should -BeExactly 'TenantGroup'
            $target.SelectedTenantGroup | Should -BeExactly 'tenantGroupBank'
            $target.TargetMemberTenantIds | Should -Be @(
                '00000000-0000-0000-0000-0000000000b2'
                '00000000-0000-0000-0000-0000000000b3'
            )
            # Kein Übergriff auf die Inhouse-Gruppe.
            $target.TargetMemberTenantIds | Should -Not -Contain '00000000-0000-0000-0000-0000000000b4'
        }

        It 'reports excluded Members of the selected group with their reasons' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupBank' `
                -Member $evaluated

            $target.ExcludedMembers.Count | Should -Be 3
            $target.ExclusionReasons | Should -Contain 'MemberConfigurationAmbiguous'
            $target.ExclusionReasons | Should -Contain 'MemberIdentityUnresolved'
            $target.ExclusionReasons | Should -Contain 'MemberNotOnboarded'
        }

        It 'returns no target IDs for an empty group' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupResource' `
                -Member $evaluated

            @($target.TargetMemberTenantIds).Count | Should -Be 0
            @($target.EligibleMembers).Count | Should -Be 0
            @($target.ExcludedMembers).Count | Should -Be 0
        }

        It 'returns an empty target list when every Member of the group is excluded' {
            $members = @(
                (New-TargetMember -Name 'A' -TenantId '00000000-0000-0000-0000-0000000000c1' -State 'AmbiguousMemberConfiguration' -Resolved $false)
                (New-TargetMember -Name 'B' -TenantId '00000000-0000-0000-0000-0000000000c2' -Resolved $false)
            )
            $evaluated = @(Get-GovernanceTemplateDeploymentTargetMember -ConfiguredMember $members)
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupBank' `
                -Member $evaluated

            @($target.TargetMemberTenantIds).Count | Should -Be 0
            @($target.EligibleMembers).Count | Should -Be 0
            @($target.ExcludedMembers).Count | Should -Be 2
        }

        It 'removes duplicate Tenant IDs from the target list' {
            $members = @(
                (New-TargetMember -Name 'A' -Fqdn 'a.example.com' -TenantId '00000000-0000-0000-0000-0000000000d1')
                (New-TargetMember -Name 'B' -Fqdn 'b.example.com' -TenantId '00000000-0000-0000-0000-0000000000d1')
            )
            $candidates = @(New-TargetCandidate -TenantId '00000000-0000-0000-0000-0000000000d1')
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $members `
                    -OnboardingCandidate $candidates
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupBank' `
                -Member $evaluated

            @($target.TargetMemberTenantIds).Count | Should -Be 0
        }

        It 'preserves the template identity and classification in the target contract' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'SingleMember' `
                -SelectedMemberTenantId '00000000-0000-0000-0000-0000000000b2' `
                -Member $evaluated

            $target.TemplateId | Should -BeExactly 'add3c948-da6c-44d0-ba18-92d1c896c95c'
            $target.TemplateVersion | Should -Be 1
            $target.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }

        It 'keeps the target contract fields complete' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupBank' `
                -Member $evaluated
            $names = @($target.PSObject.Properties.Name)

            foreach ($field in @(
                    'TemplateId'
                    'TemplateVersion'
                    'TemplateManagementState'
                    'DeploymentScope'
                    'SelectedTenantGroup'
                    'TargetMemberTenantIds'
                    'EligibleMembers'
                    'ExcludedMembers'
                    'ExclusionReasons'
                )) {
                $names | Should -Contain $field
            }
        }
    }

    Context 'scope menu and selection screens' {
        It 'renders the scope menu without preselecting a scope' {
            $captured = @(Write-GovernanceTemplateDeploymentScopeMenu -Template (New-TargetTemplate) *>&1)
            $lines = @(Get-TargetLine -Output $captured)

            $lines | Should -Contain 'BEREITSTELLUNGSUMFANG'
            $lines | Should -Contain 'Template: LAB-DirectoryReaders | v1'
            $lines | Should -Contain '[1] Einen bestimmten Member auswählen'
            $lines | Should -Contain '[2] Eine Tenant-Gruppe auswählen'
            $lines | Should -Contain '[H] Zurück'
        }

        It 'renders numbered eligible Members and unnumbered excluded Members' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $captured = @(Write-GovernanceTemplateDeploymentMemberSelection -Member $evaluated *>&1)
            $lines = @(Get-TargetLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'ZIEL-MEMBER'
            $joined | Should -Match '\[1\] Member002 \| m365x61557987\.onmicrosoft\.com'
            $joined | Should -Match '\[2\] Member003 \| member003\.onmicrosoft\.com'
            $joined | Should -Match '\[3\] Member004 \| member004\.onmicrosoft\.com'
            $lines | Should -Contain 'NICHT AUSWÄHLBAR'
            @($lines | Where-Object { $_ -match '^\[\d+\] .*Ambiguous' }).Count | Should -Be 0
        }

        It 'renders the configured Tenant groups with their short labels' {
            $world = New-TargetWorld
            $captured = @(Write-GovernanceTemplateDeploymentGroupSelection -TenantGroup $world.Group *>&1)
            $lines = @(Get-TargetLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'TENANT-GRUPPE AUSWÄHLEN'
            $joined | Should -Match '\[1\] Bank\s+\| tenantGroupBank'
            $joined | Should -Match '\[2\] Inhouse\s+\| tenantGroupInhouse'
            $joined | Should -Match '\[3\] Resource\s+\| tenantGroupResource'
        }

        It 'renders the single-Member target result' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'SingleMember' `
                -SelectedMemberTenantId '00000000-0000-0000-0000-0000000000b2' `
                -Member $evaluated
            $captured = @(
                Write-GovernanceTemplateDeploymentTargetResult -Target $target -Template $world.Template *>&1
            )
            $lines = @(Get-TargetLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'ZIELAUSWAHL ABGESCHLOSSEN'
            $lines | Should -Contain 'Umfang: Einzelner Member'
            $lines | Should -Contain 'Ziel: Member002'
            $lines | Should -Contain 'Member-Tenant-ID: 00000000-0000-0000-0000-0000000000b2'
            $joined | Should -Match 'Ausgewählte Member: 1 \| Ausgeschlossen: 0'
            $joined | Should -Match 'Bereitstellungsplanung wird in Task 6 implementiert'
            $lines | Should -Contain '[Z] Zurück zur Zielauswahl'
            $lines | Should -Contain '[H] Hauptmenü'
        }

        It 'renders the Tenant-group target result with the exclusion breakdown' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupBank' `
                -Member $evaluated
            $captured = @(
                Write-GovernanceTemplateDeploymentTargetResult -Target $target -Template $world.Template *>&1
            )
            $lines = @(Get-TargetLine -Output $captured)
            $joined = $lines -join [Environment]::NewLine

            $lines | Should -Contain 'Umfang: Tenant-Gruppe'
            $lines | Should -Contain 'Gruppe: Bank | tenantGroupBank'
            $joined | Should -Match 'Konfigurierte Member: 5 \| Bereitstellungsfähig: 2 \| Ausgeschlossen: 3'
            $lines | Should -Contain 'AUSGESCHLOSSENE MEMBER'
            $joined | Should -Match 'Ambiguous \| amb\.example\.com'
        }

        It 'never claims deployment is possible for an empty group' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $world.Template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupResource' `
                -Member $evaluated
            $captured = @(
                Write-GovernanceTemplateDeploymentTargetResult -Target $target -Template $world.Template *>&1
            )
            $joined = @(Get-TargetLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'kein bereitstellungsfähiges Ziel'
            $joined | Should -Not -Match 'Beziehung erstellt'
            $joined | Should -Not -Match 'bereitgestellt'
        }
    }

    Context 'selection input' {
        It 'accepts 1 for a single Member and 2 for a Tenant group' {
            $ui1 = New-TargetHostUi -Answer @('1')
            Read-GovernanceTemplateDeploymentScope -HostUi $ui1 | Should -BeExactly 'SingleMember'

            $ui2 = New-TargetHostUi -Answer @('2')
            Read-GovernanceTemplateDeploymentScope -HostUi $ui2 | Should -BeExactly 'TenantGroup'
        }

        It 'returns Back on H and on empty input in the scope menu' {
            $uiH = New-TargetHostUi -Answer @('H')
            Read-GovernanceTemplateDeploymentScope -HostUi $uiH | Should -BeExactly 'Back'

            $uiEmpty = New-TargetHostUi -Answer @('')
            Read-GovernanceTemplateDeploymentScope -HostUi $uiEmpty | Should -BeExactly 'Back'
        }

        It 'repeats the scope prompt on an invalid answer' {
            $ui = New-TargetHostUi -Answer @('9', '2')
            $captured = @(Read-GovernanceTemplateDeploymentScope -HostUi $ui *>&1)
            $joined = @(Get-TargetLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'Bitte \[1\] für einen Member, \[2\] für eine Tenant-Gruppe oder \[H\]'
        }

        It 'resolves a valid Member number to the exact Tenant ID' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $ui = New-TargetHostUi -Answer @('2')
            $result = Read-GovernanceTemplateDeploymentMemberSelection -Member $evaluated -HostUi $ui

            $result.Decision | Should -BeExactly 'Selected'
            $result.Selection.MemberTenantId | Should -BeExactly '00000000-0000-0000-0000-0000000000b3'
        }

        It 'rejects an invalid Member number and repeats the prompt' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $ui = New-TargetHostUi -Answer @('99', '1')
            $captured = @(Read-GovernanceTemplateDeploymentMemberSelection -Member $evaluated -HostUi $ui *>&1)
            $result = @($captured | Where-Object { $null -ne $_.PSObject.Properties['Decision'] })[0]
            $joined = @(Get-TargetLine -Output $captured) -join [Environment]::NewLine

            $result.Decision | Should -BeExactly 'Selected'
            $result.Selection.MemberTenantId | Should -BeExactly '00000000-0000-0000-0000-0000000000b2'
            $joined | Should -Match 'Bitte eine Nummer zwischen 1 und 3'
        }

        It 'does not select a Member on empty input' {
            $world = New-TargetWorld
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $ui = New-TargetHostUi -Answer @('')
            $result = Read-GovernanceTemplateDeploymentMemberSelection -Member $evaluated -HostUi $ui

            $result.Decision | Should -BeExactly 'Back'
            $result.Selection | Should -BeNullOrEmpty
        }

        It 'resolves a valid group number to the exact configured group name' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('2')
            $result = Read-GovernanceTemplateDeploymentGroupSelection -TenantGroup $world.Group -HostUi $ui

            $result.Decision | Should -BeExactly 'Selected'
            $result.Selection.Name | Should -BeExactly 'tenantGroupInhouse'
        }

        It 'rejects an invalid group number and repeats the prompt' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('7', '3')
            $captured = @(Read-GovernanceTemplateDeploymentGroupSelection -TenantGroup $world.Group -HostUi $ui *>&1)
            $result = @($captured | Where-Object { $null -ne $_.PSObject.Properties['Decision'] })[0]
            $joined = @(Get-TargetLine -Output $captured) -join [Environment]::NewLine

            $result.Selection.Name | Should -BeExactly 'tenantGroupResource'
            $joined | Should -Match 'Bitte eine Nummer zwischen 1 und 3'
        }

        It 'does not select a group on empty input' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('')
            $result = Read-GovernanceTemplateDeploymentGroupSelection -TenantGroup $world.Group -HostUi $ui

            $result.Decision | Should -BeExactly 'Back'
            $result.Selection | Should -BeNullOrEmpty
        }
    }

    Context 'navigation' {
        It 'walks template selection to scope to Member to result and back' {
            $world = New-TargetWorld
            $inventory = @(
                [pscustomobject]@{
                    Id = 'add3c948-da6c-44d0-ba18-92d1c896c95c'; DisplayName = 'LAB-DirectoryReaders'
                    Version = 1; TemplateManagementState = 'UntrackedTemplate'
                    RoleCount = 1; ApplicationCount = 0
                    RoleAssignmentsAvailable = $true; ApplicationAssignmentsAvailable = $true
                }
            )
            # 1 = Template, W = Zielauswahl, 1 = Member, 1 = Member002, Z = zurück, H = Hauptmenü
            $ui = New-TargetHostUi -Answer @('1', 'W', '1', '1', 'Z', 'H')
            $captured = @(
                Show-GovernanceTemplateDeploymentSelection `
                    -Template $inventory `
                    -ConfiguredMember $world.Member `
                    -TenantGroup $world.Group `
                    -OnboardingCandidate $world.Candidate `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-TargetLine -Output $captured)

            $lines | Should -Contain 'TEMPLATE BEREITSTELLEN'
            $lines | Should -Contain 'BEREITSTELLUNGSUMFANG'
            $lines | Should -Contain 'ZIEL-MEMBER'
            $lines | Should -Contain 'ZIELAUSWAHL ABGESCHLOSSEN'
            $lines | Should -Contain 'HAUPTMENÜ'
        }

        It 'returns from the target result to the scope menu with Z' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('1', '1', 'Z', 'H')
            $captured = @(
                Show-GovernanceTemplateDeploymentTarget `
                    -Template (New-TargetTemplate) `
                    -ConfiguredMember $world.Member `
                    -TenantGroup $world.Group `
                    -OnboardingCandidate $world.Candidate `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-TargetLine -Output $captured)

            @($lines | Where-Object { $_ -eq 'BEREITSTELLUNGSUMFANG' }).Count | Should -Be 2
        }

        It 'returns Back from the scope menu on H' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('H')
            $outcome = Show-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -ConfiguredMember $world.Member `
                -TenantGroup $world.Group `
                -OnboardingCandidate $world.Candidate `
                -HostUi $ui

            $outcome | Should -BeExactly 'Back'
        }

        It 'returns MainMenu from the target result on H' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('1', '1', 'H')
            $outcome = Show-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -ConfiguredMember $world.Member `
                -TenantGroup $world.Group `
                -OnboardingCandidate $world.Candidate `
                -HostUi $ui

            $outcome | Should -BeExactly 'MainMenu'
        }

        It 'returns to the scope menu when the Member selection is cancelled' {
            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('1', 'H', 'H')
            $captured = @(
                Show-GovernanceTemplateDeploymentTarget `
                    -Template (New-TargetTemplate) `
                    -ConfiguredMember $world.Member `
                    -TenantGroup $world.Group `
                    -OnboardingCandidate $world.Candidate `
                    -HostUi $ui *>&1
            )
            $lines = @(Get-TargetLine -Output $captured)

            @($lines | Where-Object { $_ -eq 'BEREITSTELLUNGSUMFANG' }).Count | Should -Be 2
        }
    }

    Context 'read-only guarantees' {
        It 'never calls Graph, authentication or PIM during target selection' {
            Mock Invoke-MgGraphRequest { throw 'Die Zielauswahl darf keinen Graph-Aufruf auslösen.' }
            Mock Connect-AzureApiEngine { throw 'Die Zielauswahl darf keine Anmeldung auslösen.' }
            Mock New-AzureApiEngine { throw 'Die Zielauswahl darf keine Engine erzeugen.' }
            Mock Invoke-GovernanceToolkitScript { throw 'Die Zielauswahl darf kein Skript erneut ausführen.' }

            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('2', '1', 'H')
            $null = Show-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -ConfiguredMember $world.Member `
                -TenantGroup $world.Group `
                -OnboardingCandidate $world.Candidate `
                -HostUi $ui

            Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly
            Should -Invoke Connect-AzureApiEngine -Times 0 -Exactly
            Should -Invoke New-AzureApiEngine -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceToolkitScript -Times 0 -Exactly
        }

        It 'never creates a request, plan or relationship' {
            Mock New-GovernanceRequest { throw 'Die Zielauswahl darf keinen Request anlegen.' }
            Mock Invoke-GovernanceMaintenanceRequestCreation { throw 'Die Zielauswahl darf keine Request-Erstellung starten.' }
            Mock Invoke-GovernanceMaintenanceUpdate { throw 'Die Zielauswahl darf Option [5] nicht aufrufen.' }
            Mock New-GovernanceMaintenanceUpdatePlan { throw 'Die Zielauswahl darf keinen Plan erzeugen.' }

            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('1', '1', 'H')
            $null = Show-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -ConfiguredMember $world.Member `
                -TenantGroup $world.Group `
                -OnboardingCandidate $world.Candidate `
                -HostUi $ui

            Should -Invoke New-GovernanceRequest -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceMaintenanceRequestCreation -Times 0 -Exactly
            Should -Invoke Invoke-GovernanceMaintenanceUpdate -Times 0 -Exactly
            Should -Invoke New-GovernanceMaintenanceUpdatePlan -Times 0 -Exactly
        }

        It 'keeps the configured Member metadata unchanged' {
            $world = New-TargetWorld
            $before = @($world.Member | ForEach-Object { "$($_.MemberName)|$($_.MemberTenantId)|$($_.Group)" })
            $ui = New-TargetHostUi -Answer @('2', '1', 'H')
            $null = Show-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -ConfiguredMember $world.Member `
                -TenantGroup $world.Group `
                -OnboardingCandidate $world.Candidate `
                -HostUi $ui
            $after = @($world.Member | ForEach-Object { "$($_.MemberName)|$($_.MemberTenantId)|$($_.Group)" })

            $after | Should -Be $before
        }

        It 'does not reload the template inventory or the configuration' {
            Mock Get-GovernanceTemplateInventory { throw 'Das Inventar darf nicht erneut gelesen werden.' }
            Mock Get-ManagedTemplate { throw 'Das Inventar darf nicht erneut gelesen werden.' }
            Mock Read-GovernanceConfiguration { throw 'Die Konfiguration darf nicht erneut gelesen werden.' }

            $world = New-TargetWorld
            $ui = New-TargetHostUi -Answer @('1', '1', 'H')
            $null = Show-GovernanceTemplateDeploymentTarget `
                -Template (New-TargetTemplate) `
                -ConfiguredMember $world.Member `
                -TenantGroup $world.Group `
                -OnboardingCandidate $world.Candidate `
                -HostUi $ui

            Should -Invoke Get-GovernanceTemplateInventory -Times 0 -Exactly
            Should -Invoke Get-ManagedTemplate -Times 0 -Exactly
            Should -Invoke Read-GovernanceConfiguration -Times 0 -Exactly
        }
    }

    Context 'template identity is preserved' {
        It 'keeps the selected Template ID and classification through the target selection' {
            $world = New-TargetWorld
            $template = New-TargetTemplate -Id 'exact-template-id' -Name 'LAB-DirectoryReaders' -Version 3
            $ui = New-TargetHostUi -Answer @('1', '1', 'H')
            $captured = @(
                Show-GovernanceTemplateDeploymentTarget `
                    -Template $template `
                    -ConfiguredMember $world.Member `
                    -TenantGroup $world.Group `
                    -OnboardingCandidate $world.Candidate `
                    -HostUi $ui *>&1
            )
            $joined = @(Get-TargetLine -Output $captured) -join [Environment]::NewLine

            $joined | Should -Match 'Template: LAB-DirectoryReaders \| v3'
            $template.TemplateId | Should -BeExactly 'exact-template-id'
            $template.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }

        It 'does not infer a Tenant group from the template name' {
            $world = New-TargetWorld
            $template = New-TargetTemplate -Name 'Bnk-Tier1-01'
            $evaluated = @(
                Get-GovernanceTemplateDeploymentTargetMember `
                    -ConfiguredMember $world.Member `
                    -OnboardingCandidate $world.Candidate
            )
            $target = New-GovernanceTemplateDeploymentTarget `
                -Template $template `
                -DeploymentScope 'TenantGroup' `
                -SelectedTenantGroup 'tenantGroupInhouse' `
                -Member $evaluated

            $target.SelectedTenantGroup | Should -BeExactly 'tenantGroupInhouse'
            $target.TemplateManagementState | Should -BeExactly 'UntrackedTemplate'
        }
    }
}
