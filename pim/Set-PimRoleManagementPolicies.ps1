#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $Tenant,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $ConfigurationPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-GraphGetAll {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string] $Uri
    )

    $items = @()
    $nextLink = $Uri

    while ($nextLink) {
        $requestParameters = @{
            Method     = 'GET'
            Uri        = $nextLink
            OutputType = 'PSObject'
        }

        $response = Invoke-MgGraphRequest @requestParameters

        $valueProperty = $response.PSObject.Properties['value']

        if ($null -eq $valueProperty) {
            return $response
        }

        $items += @($valueProperty.Value)

        $nextLinkProperty = $response.PSObject.Properties['@odata.nextLink']
        $nextLink = if ($null -ne $nextLinkProperty) {
            $nextLinkProperty.Value
        }
        else {
            $null
        }
    }

    return $items
}

function Merge-GraphObject {
    <#
        Recursively merges an override into a default object.

        Object properties are merged recursively.
        Arrays and scalar values in the override replace defaults.
        Explicit JSON null values also replace defaults.
    #>
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object] $Default,

        [AllowNull()]
        [object] $Override
    )

    if ($null -eq $Override) {
        return $null
    }

    $overrideIsObject = $Override -is [pscustomobject] -or
        $Override -is [System.Collections.IDictionary]

    if (-not $overrideIsObject) {
        return $Override
    }

    $result = [ordered]@{}

    if ($Default -is [pscustomobject]) {
        foreach ($property in $Default.PSObject.Properties) {
            $result[$property.Name] = $property.Value
        }
    }
    elseif ($Default -is [System.Collections.IDictionary]) {
        foreach ($key in $Default.Keys) {
            $result[[string] $key] = $Default[$key]
        }
    }

    if ($Override -is [pscustomobject]) {
        $overrideProperties = $Override.PSObject.Properties
    }
    else {
        $overrideProperties = foreach ($key in $Override.Keys) {
            [pscustomobject]@{
                Name  = [string] $key
                Value = $Override[$key]
            }
        }
    }

    foreach ($property in $overrideProperties) {
        $name = $property.Name
        $overrideValue = $property.Value

        $defaultValue = if ($result.Contains($name)) {
            $result[$name]
        }
        else {
            $null
        }

        $defaultIsObject = $defaultValue -is [pscustomobject] -or
            $defaultValue -is [System.Collections.IDictionary]

        $overrideValueIsObject = $overrideValue -is [pscustomobject] -or
            $overrideValue -is [System.Collections.IDictionary]

        if ($defaultIsObject -and $overrideValueIsObject) {
            $result[$name] = Merge-GraphObject `
                -Default $defaultValue `
                -Override $overrideValue
        }
        else {
            $result[$name] = $overrideValue
        }
    }

    return [pscustomobject] $result
}

function Assert-ExpirationRule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Rule
    )

    $expectedType =
        '#microsoft.graph.unifiedRoleManagementPolicyExpirationRule'

    if ($Rule.'@odata.type' -ne $expectedType) {
        throw "The rule must have @odata.type '$expectedType'."
    }

    if ($Rule.id -ne 'Expiration_EndUser_Assignment') {
        throw (
            "Expected rule id 'Expiration_EndUser_Assignment'; " +
            "received '$($Rule.id)'."
        )
    }

    if ([string]::IsNullOrWhiteSpace($Rule.maximumDuration)) {
        throw "The rule property 'maximumDuration' is required."
    }

    try {
        [void] [System.Xml.XmlConvert]::ToTimeSpan(
            [string] $Rule.maximumDuration
        )
    }
    catch {
        throw (
            "Invalid ISO 8601 duration '$($Rule.maximumDuration)': " +
            $_.Exception.Message
        )
    }

    if ($Rule.target.caller -ne 'EndUser' -or
        $Rule.target.level -ne 'Assignment') {
        throw "The rule target must address EndUser/Assignment."
    }
}

function Assert-EnablementRule {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object] $Rule
    )

    $expectedType =
        '#microsoft.graph.unifiedRoleManagementPolicyEnablementRule'

    if ($Rule.'@odata.type' -ne $expectedType) {
        throw "The enablement rule must have @odata.type '$expectedType'."
    }

    if ($Rule.id -ne 'Enablement_EndUser_Assignment') {
        throw "Expected enablement rule id 'Enablement_EndUser_Assignment'."
    }

    if ($Rule.target.caller -ne 'EndUser' -or
        $Rule.target.level -ne 'Assignment') {
        throw 'The enablement rule target must address EndUser/Assignment.'
    }

    $enabledRulesProperty = $Rule.PSObject.Properties['enabledRules']

    if ($null -eq $enabledRulesProperty -or
        $null -eq $enabledRulesProperty.Value) {
        throw "The enablement rule requires 'enabledRules'; use [] for none."
    }

    if ($enabledRulesProperty.Value -isnot [System.Array]) {
        throw "'enabledRules' must be a JSON array."
    }

    $supportedRules = @(
        'MultiFactorAuthentication'
        'Justification'
        'Ticketing'
    )

    foreach ($enabledRule in $enabledRulesProperty.Value) {
        if ($enabledRule -cnotin $supportedRules) {
            throw "Unsupported activation requirement '$enabledRule'."
        }
    }
}

$configParameters = @{
    LiteralPath = $ConfigurationPath
    Raw         = $true
}

$config = Get-Content @configParameters | ConvertFrom-Json


if ($null -eq $config.defaults.activationRule) {
    throw "Configuration property 'defaults.activationRule' is required."
}

$scopeId = if ($config.scopeId) {
    [string] $config.scopeId
}
else {
    '/'
}

$scopeType = if ($config.scopeType) {
    [string] $config.scopeType
}
else {
    'DirectoryRole'
}

$overridesByRole = @{}

foreach ($override in @($config.roleOverrides)) {
    $roleDefinitionId = [string] $override.roleDefinitionId

    if ([string]::IsNullOrWhiteSpace($roleDefinitionId)) {
        throw "Every role override requires 'roleDefinitionId'."
    }

    if ($overridesByRole.ContainsKey($roleDefinitionId)) {
        throw "Duplicate override for role '$roleDefinitionId'."
    }

    $overridesByRole[$roleDefinitionId] = $override
}

$connectParameters = @{
    TenantId  = $Tenant
    Scopes    = 'RoleManagementPolicy.ReadWrite.Directory'
    NoWelcome = $true
}


Connect-MgGraph @connectParameters

$context = Get-MgContext

if ([string]::IsNullOrWhiteSpace($context.TenantId)) {
    throw 'Microsoft Graph did not return a connected tenant ID.'
}

[guid] $parsedTenantId = [guid]::Empty

if ([guid]::TryParse($Tenant, [ref] $parsedTenantId)) {
    if ([guid] $context.TenantId -ne $parsedTenantId) {
        throw (
            "Connected tenant '$($context.TenantId)' does not match " +
            "requested tenant '$Tenant'."
        )
    }
}
else {
    $organizationRequest = @{
        Method     = 'GET'
        Uri        = 'https://graph.microsoft.com/v1.0/organization?$select=id,verifiedDomains'
        OutputType = 'PSObject'
    }

    $organizationResponse = Invoke-MgGraphRequest @organizationRequest
    $organization = @($organizationResponse.value)[0]

    if ($null -eq $organization) {
        throw 'Microsoft Graph returned no organization for the connected tenant.'
    }

    $verifiedDomainNames = @(
        $organization.verifiedDomains |
            ForEach-Object { $_.name }
    )

    if ($Tenant -notin $verifiedDomainNames) {
        throw (
            "Connected tenant '$($organization.id)' does not contain " +
            "'$Tenant' in its verified domains."
        )
    }
}


$scopeFilter = $scopeId.Replace("'", "''")
$scopeTypeFilter = $scopeType.Replace("'", "''")

$assignmentsUri = (
    'https://graph.microsoft.com/v1.0/' +
    'policies/roleManagementPolicyAssignments' +
    "?`$filter=scopeId eq '$scopeFilter' " +
    "and scopeType eq '$scopeTypeFilter'"
)

$policyAssignments = @(Invoke-GraphGetAll -Uri $assignmentsUri)

$ruleNames = @(
    'activationRule'
    'enablementRule'
)

$pendingUpdates = @(
    foreach ($assignment in $policyAssignments) {
        $roleDefinitionId = [string] $assignment.roleDefinitionId
        $roleDisplayName = $roleDefinitionId
        $roleOverride = $null

        if ($overridesByRole.ContainsKey($roleDefinitionId)) {
            $roleOverride = $overridesByRole[$roleDefinitionId]
            $displayNameProperty =
                $roleOverride.PSObject.Properties['roleDisplayName']

            if ($null -ne $displayNameProperty -and
                -not [string]::IsNullOrWhiteSpace(
                    [string] $displayNameProperty.Value
                )) {
                $roleDisplayName = [string] $displayNameProperty.Value
            }
        }

        foreach ($ruleName in $ruleNames) {
            $defaultProperty =
                $config.defaults.PSObject.Properties[$ruleName]

            $overrideProperty = if ($null -ne $roleOverride) {
                $roleOverride.PSObject.Properties[$ruleName]
            }
            else {
                $null
            }

            # An omitted rule is not managed by this configuration.
            if ($null -eq $defaultProperty) {
                if ($null -ne $overrideProperty) {
                    throw (
                        "Role '$roleDefinitionId' overrides '$ruleName', " +
                        "but defaults.$ruleName is missing."
                    )
                }

                continue
            }

            if ($null -eq $defaultProperty.Value) {
                throw "defaults.$ruleName must not be null."
            }

            $effectiveRule = $defaultProperty.Value

            if ($null -ne $overrideProperty) {
                if ($null -eq $overrideProperty.Value) {
                    throw (
                        "Role '$roleDefinitionId' has a null '$ruleName' override."
                    )
                }

                $mergeParameters = @{
                    Default  = $defaultProperty.Value
                    Override = $overrideProperty.Value
                }

                $effectiveRule = Merge-GraphObject @mergeParameters
            }

            $validationParameters = @{
                Rule = $effectiveRule
            }

            switch ($ruleName) {
                'activationRule' {
                    Assert-ExpirationRule @validationParameters
                    $summary = "maximumDuration=$($effectiveRule.maximumDuration)"
                }

                'enablementRule' {
                    Assert-EnablementRule @validationParameters

                    $requirements = @($effectiveRule.enabledRules) -join ', '
                    if ([string]::IsNullOrEmpty($requirements)) {
                        $requirements = '(none)'
                    }

                    $summary = "enabledRules=$requirements"
                }
            }

            $policyId = [uri]::EscapeDataString(
                [string] $assignment.policyId
            )

            $ruleId = [uri]::EscapeDataString(
                [string] $effectiveRule.id
            )

            $ruleUri = (
                'https://graph.microsoft.com/v1.0/' +
                "policies/roleManagementPolicies/$policyId/rules/$ruleId"
            )

            $jsonParameters = @{
                Depth    = 20
                Compress = $true
            }

            [pscustomobject]@{
                Uri         = $ruleUri
                Body        = $effectiveRule | ConvertTo-Json @jsonParameters
                Description = '{0} ({1}), {2}: {3}' -f
                    $roleDisplayName,
                    $roleDefinitionId,
                    $effectiveRule.id,
                    $summary
            }
        }
    }
)

foreach ($update in $pendingUpdates) {
    if ($PSCmdlet.ShouldProcess(
        $update.Description,
        'Update PIM activation settings'
    )) {
        $requestParameters = @{
            Method      = 'PATCH'
            Uri         = $update.Uri
            Body        = $update.Body
            ContentType = 'application/json'
        }

        $null = Invoke-MgGraphRequest @requestParameters
        Write-Host "Updated $($update.Description)"
    }
}

foreach ($roleDefinitionId in $overridesByRole.Keys) {
    $matchedAssignment = $policyAssignments |
        Where-Object {
            $_.roleDefinitionId -eq $roleDefinitionId
        }

    if (-not $matchedAssignment) {
        Write-Warning (
            "No PIM policy assignment was found for configured override " +
            "'$roleDefinitionId'."
        )
    }
}