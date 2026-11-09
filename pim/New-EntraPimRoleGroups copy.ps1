#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$JsonPath,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantFqdn
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Invoke-GraphRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST')]
        [string]$Method,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Uri,

        [Parameter()]
        [hashtable]$Body
    )

    $requestParameters = @{
        Method      = $Method
        Uri         = $Uri
        ContentType = 'application/json'
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = $Body | ConvertTo-Json -Depth 20 -Compress
    }

    Invoke-MgGraphRequest @requestParameters
}

function Get-GraphCollection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Uri
    )

    $items = [System.Collections.Generic.List[object]]::new()
    $nextUri = $Uri

    while (-not [string]::IsNullOrWhiteSpace($nextUri)) {
        $requestParameters = @{
            Method = 'GET'
            Uri    = $nextUri
        }
        $response = Invoke-GraphRequest @requestParameters

        $valueProperty = $response.PSObject.Properties['value']
        if ($null -ne $valueProperty -and $null -ne $valueProperty.Value) {
            foreach ($item in @($valueProperty.Value)) {
                $items.Add($item)
            }
        }

        $nextLinkProperty = $response.PSObject.Properties['@odata.nextLink']

        if (
            $null -ne $nextLinkProperty -and
            -not [string]::IsNullOrWhiteSpace([string]$nextLinkProperty.Value)
        ) {
            $nextUri = [string]$nextLinkProperty.Value
        }
        else {
            $nextUri = $null
        }
    }

    return $items.ToArray()
}

function Escape-ODataString {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$Value
    )

    $Value.Replace("'", "''")
}

function Get-RoleDefinition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$RoleTemplateId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$ExpectedRoleName
    )

    $roleDefinitionId = $RoleTemplateId.ToString()

    $requestParameters = @{
        Method = 'GET'
        Uri    = 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleDefinitions/{0}?$select=id,displayName,isBuiltIn,templateId' -f $roleDefinitionId
    }

    try {
        $roleDefinition = Invoke-GraphRequest @requestParameters
    }
    catch {
        throw "Role definition '$roleDefinitionId' for '$ExpectedRoleName' was not found: $($_.Exception.Message)"
    }

    if ($roleDefinition.displayName -ne $ExpectedRoleName) {
        Write-Warning (
            "JSON roleName '{0}' does not match role definition display name '{1}'." -f
            $ExpectedRoleName,
            $roleDefinition.displayName
        )
    }

    return $roleDefinition
}

function Get-OrCreateRoleAssignableGroup {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$DisplayName
    )

    $escapedName = Escape-ODataString -Value $DisplayName
    $filter = [uri]::EscapeDataString("displayName eq '$escapedName'")

    $getGroupsParameters = @{
        Uri = 'https://graph.microsoft.com/v1.0/groups?$filter={0}&$select=id,displayName,isAssignableToRole,securityEnabled' -f $filter
    }
    $groups = @(Get-GraphCollection @getGroupsParameters)

    if ($groups.Count -gt 1) {
        throw "Multiple groups named '$DisplayName' were found. Group display names must be unique for this script."
    }

    if ($groups.Count -eq 1) {
        $group = $groups[0]

        if ($group.isAssignableToRole -ne $true) {
            throw "A group named '$DisplayName' exists, but it is not role assignable."
        }

        if ($group.securityEnabled -ne $true) {
            throw "A group named '$DisplayName' exists, but it is not security enabled."
        }

        Write-Host "Using existing role-assignable group: $DisplayName"
        return $group
    }

    Write-Host "Creating role-assignable group: $DisplayName"

    $createGroupParameters = @{
        Method = 'POST'
        Uri    = 'https://graph.microsoft.com/v1.0/groups'
        Body   = @{
            displayName        = $DisplayName
            description        = "Role-assignable group for Microsoft Entra PIM: $DisplayName"
            mailEnabled        = $false
            mailNickname       = [guid]::NewGuid().ToString('N')
            securityEnabled    = $true
            isAssignableToRole = $true
        }
    }

    return Invoke-GraphRequest @createGroupParameters
}

function Test-ActiveRoleAssignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$GroupId,

        [Parameter(Mandatory)]
        [guid]$RoleDefinitionId
    )

    $filter = [uri]::EscapeDataString(
        "principalId eq '$GroupId' and roleDefinitionId eq '$RoleDefinitionId' and directoryScopeId eq '/'"
    )

    $requestParameters = @{
        Uri = 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignmentScheduleInstances?$filter={0}&$select=id' -f $filter
    }

    $assignments = @(Get-GraphCollection @requestParameters)
    return $assignments.Count -gt 0
}

function Test-EligibleRoleAssignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$GroupId,

        [Parameter(Mandatory)]
        [guid]$RoleDefinitionId
    )

    $filter = [uri]::EscapeDataString(
        "principalId eq '$GroupId' and roleDefinitionId eq '$RoleDefinitionId' and directoryScopeId eq '/'"
    )

    $requestParameters = @{
        Uri = 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleEligibilityScheduleInstances?$filter={0}&$select=id' -f $filter
    }

    $assignments = @(Get-GraphCollection @requestParameters)
    return $assignments.Count -gt 0
}

function Invoke-PimAssignmentRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Uri,

        [Parameter(Mandatory)]
        [hashtable]$Body,

        [Parameter()]
        [ValidateRange(1, 120)]
        [int]$MaxAttempts = 30,

        [Parameter()]
        [ValidateRange(1, 300)]
        [int]$DelaySeconds = 10
    )

    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        try {
            $requestParameters = @{
                Method = 'POST'
                Uri    = $Uri
                Body   = $Body
            }

            return Invoke-GraphRequest @requestParameters
        }
        catch {
            $errorRecord = $_
            $errorTextParts = [System.Collections.Generic.List[string]]::new()

            $errorTextParts.Add($errorRecord.ToString())
            $errorTextParts.Add([string]$errorRecord.Exception.Message)

            if ($null -ne $errorRecord.ErrorDetails) {
                $errorTextParts.Add([string]$errorRecord.ErrorDetails.Message)
            }

            if ($null -ne $errorRecord.Exception.Response) {
                $response = $errorRecord.Exception.Response

                if ($null -ne $response.Content) {
                    try {
                        $responseBody = $response.Content.ReadAsStringAsync().
                            GetAwaiter().
                            GetResult()

                        $errorTextParts.Add([string]$responseBody)
                    }
                    catch {
                        # Continue using the other available error information.
                    }
                }
            }

            $errorText = $errorTextParts -join [Environment]::NewLine

            $isSubjectNotFound = (
                $errorText -match '(?i)\bSubjectNotFound\b' -or
                $errorText -match '(?i)The subject is not found'
            )

            if (-not $isSubjectNotFound) {
                throw
            }

            if ($attempt -ge $MaxAttempts) {
                throw (
                    "PIM could not resolve principal '{0}' after {1} attempts. " +
                    "The last Graph error was: {2}" -f
                    $Body.principalId,
                    $MaxAttempts,
                    $errorRecord.Exception.Message
                )
            }

            Write-Warning (
                "PIM cannot resolve principal '{0}' yet. " +
                "Retrying in {1} seconds (attempt {2} of {3})." -f
                $Body.principalId,
                $DelaySeconds,
                $attempt,
                $MaxAttempts
            )

            Start-Sleep -Seconds $DelaySeconds
        }
    }
}

function Add-ActiveRoleAssignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$GroupId,

        [Parameter(Mandatory)]
        [guid]$RoleDefinitionId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RoleName
    )

    $testParameters = @{
        GroupId          = $GroupId
        RoleDefinitionId = $RoleDefinitionId
    }

    if (Test-ActiveRoleAssignment @testParameters) {
        Write-Host "Active assignment already exists: $RoleName"
        return
    }

    Write-Host "Creating active assignment: $RoleName"

    $requestParameters = @{
        Uri         = 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleAssignmentScheduleRequests'
        MaxAttempts = 30
        DelaySeconds = 10
        Body        = @{
            action           = 'adminAssign'
            justification    = 'Created by Entra role-group provisioning script'
            principalId      = $GroupId.ToString()
            roleDefinitionId = $RoleDefinitionId.ToString()
            directoryScopeId = '/'
            scheduleInfo     = @{
                startDateTime = [DateTime]::UtcNow.ToString('o')
                expiration    = @{
                    type = 'noExpiration'
                }
            }
        }
    }

    Invoke-PimAssignmentRequest @requestParameters | Out-Null
}

function Add-EligibleRoleAssignment {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$GroupId,

        [Parameter(Mandatory)]
        [guid]$RoleDefinitionId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$RoleName
    )

    $testParameters = @{
        GroupId          = $GroupId
        RoleDefinitionId = $RoleDefinitionId
    }

    if (Test-EligibleRoleAssignment @testParameters) {
        Write-Host "Eligible assignment already exists: $RoleName"
        return
    }

    Write-Host "Creating eligible assignment: $RoleName"

    $requestParameters = @{
        Uri          = 'https://graph.microsoft.com/v1.0/roleManagement/directory/roleEligibilityScheduleRequests'
        MaxAttempts  = 30
        DelaySeconds = 10
        Body         = @{
            action           = 'adminAssign'
            justification    = 'Created by Entra role-group provisioning script'
            principalId      = $GroupId.ToString()
            roleDefinitionId = $RoleDefinitionId.ToString()
            directoryScopeId = '/'
            scheduleInfo     = @{
                startDateTime = [DateTime]::UtcNow.ToString('o')
                expiration    = @{
                    type = 'noExpiration'
                }
            }
        }
    }

    Invoke-PimAssignmentRequest @requestParameters | Out-Null
}

if (-not (Test-Path -LiteralPath $JsonPath -PathType Leaf)) {
    throw "JSON file '$JsonPath' does not exist or is not a file."
}

$resolvedJsonPath = (Resolve-Path -LiteralPath $JsonPath).Path

try {
    $configuration = @(
        Get-Content -LiteralPath $resolvedJsonPath -Raw |
            ConvertFrom-Json
    )
}
catch {
    throw "Failed to parse JSON file '$resolvedJsonPath': $($_.Exception.Message)"
}

if ($configuration.Count -eq 0) {
    throw "The JSON file '$resolvedJsonPath' contains no role entries."
}

$validatedEntries = foreach ($entry in $configuration) {
    foreach ($propertyName in @(
        'roleName',
        'roleTemplateId',
        'securityGroupName',
        'assignmentType'
    )) {
        $property = $entry.PSObject.Properties[$propertyName]

        if (
            $null -eq $property -or
            [string]::IsNullOrWhiteSpace([string]$property.Value)
        ) {
            throw "A JSON entry is missing the required property '$propertyName'."
        }
    }

    $roleDefinitionId = [guid]::Empty
    if (
        -not [guid]::TryParse(
            [string]$entry.roleTemplateId,
            [ref]$roleDefinitionId
        )
    ) {
        throw "'$($entry.roleTemplateId)' is not a valid roleTemplateId GUID."
    }

    $assignmentType = [string]$entry.assignmentType
    if ($assignmentType -notin @('Eligible', 'Active')) {
        throw (
            "assignmentType for role '{0}' must be either 'Eligible' or 'Active'." -f
            $entry.roleName
        )
    }

    [pscustomobject]@{
        RoleName         = [string]$entry.roleName
        RoleDefinitionId = $roleDefinitionId
        SecurityGroupName = [string]$entry.securityGroupName
        AssignmentType   = $assignmentType
    }
}

$duplicateGroupNames = @(
    $validatedEntries |
        Group-Object -Property SecurityGroupName |
        Where-Object Count -gt 1
)

if ($duplicateGroupNames.Count -gt 0) {
    $names = $duplicateGroupNames.Name -join ', '
    throw "Duplicate securityGroupName values were found in the JSON: $names"
}

$scopes = @(
    'Group.ReadWrite.All'
    'RoleManagement.ReadWrite.Directory'
)

$connectParameters = @{
    TenantId     = $TenantFqdn
    Scopes       = $scopes
    ContextScope = 'Process'
    NoWelcome    = $true
}

try {
    Write-Host "Connecting to Microsoft Graph tenant: $TenantFqdn"
    Connect-MgGraph @connectParameters

    $context = Get-MgContext
    if ($null -eq $context) {
        throw 'Microsoft Graph authentication did not produce a valid context.'
    }

    foreach ($entry in $validatedEntries) {
        Write-Host (
            [Environment]::NewLine +
            "Processing: $($entry.RoleName)"
        ) -ForegroundColor Cyan

        $roleDefinitionParameters = @{
            RoleTemplateId   = $entry.RoleDefinitionId
            ExpectedRoleName = $entry.RoleName
        }
        $roleDefinition = Get-RoleDefinition @roleDefinitionParameters

        $groupParameters = @{
            DisplayName = $entry.SecurityGroupName
        }
        $group = Get-OrCreateRoleAssignableGroup @groupParameters

        $assignmentParameters = @{
            GroupId          = [guid]$group.id
            RoleDefinitionId = [guid]$roleDefinition.id
            RoleName         = $entry.RoleName
        }

        switch ($entry.AssignmentType) {
            'Active' {
                Add-ActiveRoleAssignment @assignmentParameters
            }

            'Eligible' {
                Add-EligibleRoleAssignment @assignmentParameters
            }
        }
    }

    Write-Host (
        [Environment]::NewLine +
        'All entries were processed successfully.'
    ) -ForegroundColor Green
}
finally {
    Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
}