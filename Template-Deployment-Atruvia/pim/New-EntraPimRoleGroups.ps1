#Requires -Version 7.0
#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$JsonPath,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantFqdn,

    [Parameter()]
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath = "$($TenantFqdn)_pimRoleAssignments.json"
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
        OutputType  = 'PSObject'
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
        $response = Invoke-GraphRequest -Method GET -Uri $nextUri

        if ($null -eq $response) {
            throw "Graph returned a null collection response for '$nextUri'."
        }

        if ($response -is [System.Collections.IDictionary]) {
            if (-not $response.Contains('value')) {
                throw "Graph collection response is missing 'value' for '$nextUri'."
            }

            $values = $response['value']
            $nextLink = if ($response.Contains('@odata.nextLink')) {
                [string]$response['@odata.nextLink']
            }
            else {
                $null
            }
        }
        else {
            $valueProperty = $response.PSObject.Properties['value']

            if ($null -eq $valueProperty) {
                throw (
                    "Graph collection response of type '{0}' is missing 'value' for '{1}'." -f
                    $response.GetType().FullName,
                    $nextUri
                )
            }

            $values = $valueProperty.Value
            $nextLinkProperty = $response.PSObject.Properties['@odata.nextLink']

            $nextLink = if ($null -ne $nextLinkProperty) {
                [string]$nextLinkProperty.Value
            }
            else {
                $null
            }
        }

        if (
            $null -eq $values -or
            $values -is [string] -or
            $values -isnot [System.Collections.IEnumerable]
        ) {
            throw "Graph collection response contains an invalid 'value' for '$nextUri'."
        }

        foreach ($item in $values) {
            $items.Add($item)
        }

        $nextUri = $nextLink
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
            ("JSON roleName '{0}' does not match role definition display name '{1}'.") -f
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
                    (
                        "PIM could not resolve principal '{0}' after {1} attempts. " +
                        "The last Graph error was: {2}"
                    ) -f
                    $Body.principalId,
                    $MaxAttempts,
                    $errorRecord.Exception.Message
                )
            }

            Write-Warning (
                (
                    "PIM cannot resolve principal '{0}' yet. " +
                    "Retrying in {1} seconds (attempt {2} of {3})."
                ) -f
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

function Get-PimDeploymentKey {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid]$RoleTemplateId,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$GroupName,

        [Parameter(Mandatory)]
        [ValidateSet('Eligible', 'Active')]
        [string]$AssignmentType
    )

    # Serialize the components so punctuation in a group name is unambiguous.
    ConvertTo-Json -InputObject @(
        $RoleTemplateId.ToString('D')
        $GroupName.ToLowerInvariant()
        $AssignmentType.ToLowerInvariant()
    ) -Compress
}

function Read-PimDeploymentOutput {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Output path '$Path' is not a file."
    }

    try {
        $entries = ConvertFrom-Json -InputObject (
            Get-Content -LiteralPath $Path -Raw
        ) -NoEnumerate
    }
    catch {
        throw "Failed to parse output JSON '$Path': $($_.Exception.Message)"
    }

    if ($entries -isnot [array]) {
        throw "Output JSON '$Path' must contain a JSON array, including for one entry."
    }

    $seenKeys = [System.Collections.Generic.HashSet[string]]::new()

    foreach ($entry in $entries) {
        if ($entry -isnot [pscustomobject]) {
            throw "Output JSON '$Path' contains an entry that is not a JSON object."
        }

        foreach ($propertyName in @(
            'roleName',
            'roleTemplateId',
            'securityGroupName',
            'assignmentType',
            'roleAssignableSecurityGroupName',
            'roleAssignableSecurityGroupObjectId'
        )) {
            $property = $entry.PSObject.Properties[$propertyName]

            if (
                $null -eq $property -or
                [string]::IsNullOrWhiteSpace([string]$property.Value)
            ) {
                throw "An output entry is missing '$propertyName'."
            }
        }

        $templateId = [guid]::Empty
        $groupId = [guid]::Empty

        if (
            -not [guid]::TryParse(
                [string]$entry.roleTemplateId, [ref]$templateId
            ) -or
            $templateId -eq [guid]::Empty
        ) {
            throw "Invalid roleTemplateId in output for '$($entry.roleName)'."
        }

        if (
            -not [guid]::TryParse(
                [string]$entry.roleAssignableSecurityGroupObjectId, [ref]$groupId
            ) -or
            $groupId -eq [guid]::Empty
        ) {
            throw "Invalid group object ID in output for '$($entry.roleName)'."
        }

        if ($entry.assignmentType -notin @('Eligible', 'Active')) {
            throw "Invalid assignmentType in output for '$($entry.roleName)'."
        }

        if ($entry.securityGroupName -cne $entry.roleAssignableSecurityGroupName) {
            throw "The two group-name fields differ in output for '$($entry.roleName)'."
        }

        $key = Get-PimDeploymentKey `
            -RoleTemplateId $templateId `
            -GroupName $entry.roleAssignableSecurityGroupName `
            -AssignmentType $entry.assignmentType

        if (-not $seenKeys.Add($key)) {
            throw "Duplicate output entry for '$($entry.roleName)' and '$($entry.roleAssignableSecurityGroupName)'."
        }

        Write-Output $entry
    }
}

function Save-PimJsonArray {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Entries
    )

    $directory = [System.IO.Path]::GetDirectoryName($Path)
    [System.IO.Directory]::CreateDirectory($directory) | Out-Null

    $temporaryPath = Join-Path $directory (
        '.pim-{0}.tmp' -f [guid]::NewGuid().ToString('N')
    )

    try {
        $json = ConvertTo-Json -InputObject @($Entries) -Depth 20

        Set-Content -LiteralPath $temporaryPath -Value $json -Encoding utf8NoBOM

        # The temporary file is in the destination directory.
        [System.IO.File]::Move($temporaryPath, $Path, $true)
    }
    finally {
        if (Test-Path -LiteralPath $temporaryPath) {
            Remove-Item -LiteralPath $temporaryPath -Force
        }
    }
}

if (-not (Test-Path -LiteralPath $JsonPath -PathType Leaf)) {
    throw "JSON file '$JsonPath' does not exist or is not a file."
}


$inputPathInfo = Resolve-Path -LiteralPath $JsonPath

if ($inputPathInfo.Provider.Name -ne 'FileSystem') {
    throw 'JsonPath must be a filesystem path.'
}

$resolvedJsonPath = $inputPathInfo.ProviderPath

$outputProvider = $null
$outputDrive = $null

$resolvedOutputPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $OutputPath,
    [ref]$outputProvider,
    [ref]$outputDrive
)

if ($outputProvider.Name -ne 'FileSystem') {
    throw 'OutputPath must be a filesystem path.'
}

$pathComparison = if ($IsWindows) {
    [System.StringComparison]::OrdinalIgnoreCase
}
else {
    [System.StringComparison]::Ordinal
}

if ([string]::Equals(
    $resolvedJsonPath,
    $resolvedOutputPath,
    $pathComparison
)) {
    throw 'JsonPath and OutputPath must refer to different files.'
}

Write-Host "Input JSON:  $resolvedJsonPath"
Write-Host "Output JSON: $resolvedOutputPath"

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

$validatedEntries = @(
    foreach ($entry in $configuration) {
        if ($entry -isnot [pscustomobject]) {
            throw 'Each input entry must be a JSON object.'
        }

        foreach ($propertyName in @(
            'roleName',
            'roleTemplateId',
            'roleAssignableSecurityGroupName',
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
            ) -or
            $roleDefinitionId -eq [guid]::Empty
        ) {
            throw "'$($entry.roleTemplateId)' is not a valid roleTemplateId GUID."
        }

        $assignmentType = switch ([string]$entry.assignmentType) {
            'Eligible' { 'Eligible' }
            'Active'   { 'Active' }
            default {
                throw "assignmentType for '$($entry.roleName)' must be 'Eligible' or 'Active'."
            }
        }

        [pscustomobject]@{
            RoleName                        = [string]$entry.roleName
            RoleDefinitionId                = $roleDefinitionId
            RoleAssignableSecurityGroupName = [string]$entry.roleAssignableSecurityGroupName
            AssignmentType                  = $assignmentType
        }
    }
)

$duplicateGroupNames = @(
    $validatedEntries |
        Group-Object -Property RoleAssignableSecurityGroupName |
        Where-Object Count -gt 1
)

if ($duplicateGroupNames.Count -gt 0) {
    $names = $duplicateGroupNames.Name -join ', '
    throw "Duplicate roleAssignableSecurityGroupName values were found in the input JSON: $names"
}

$deploymentEntries = [System.Collections.Generic.List[object]]::new()

$previousEntriesByKey = @{}

foreach ($savedEntry in @(Read-PimDeploymentOutput -Path $resolvedOutputPath)) {
    $key = Get-PimDeploymentKey `
        -RoleTemplateId ([guid]$savedEntry.roleTemplateId) `
        -GroupName $savedEntry.roleAssignableSecurityGroupName `
        -AssignmentType $savedEntry.assignmentType

    $previousEntriesByKey[$key] = $savedEntry
}

# Build a fresh snapshot from this run's input.
$deploymentEntries = [System.Collections.Generic.List[object]]::new()

$outputDirectory = [System.IO.Path]::GetDirectoryName($resolvedOutputPath)
[System.IO.Directory]::CreateDirectory($outputDirectory) | Out-Null

Write-Host "Loaded $($previousEntriesByKey.Count) previous entries for object-ID checks."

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

        # This helper looks up the group first and validates existing groups.
        $group = Get-OrCreateRoleAssignableGroup `
            -DisplayName $entry.RoleAssignableSecurityGroupName

        $resolvedGroupId = [guid]$group.id

        if ($resolvedGroupId -eq [guid]::Empty) {
            throw "Graph returned an empty group ID for '$($entry.RoleName)'."
        }

        if (
            [string]$group.displayName -cne
            $entry.RoleAssignableSecurityGroupName
        ) {
            throw (
                ("Group-name mismatch for role '{0}'. Requested '{1}', Graph returned '{2}'.") -f
                $entry.RoleName,
                $entry.RoleAssignableSecurityGroupName,
                $group.displayName
            )
        }

        $entryKey = Get-PimDeploymentKey `
            -RoleTemplateId $entry.RoleDefinitionId `
            -GroupName $entry.RoleAssignableSecurityGroupName `
            -AssignmentType $entry.AssignmentType

        $hasPreviousEntry = $previousEntriesByKey.ContainsKey($entryKey)

        if ($hasPreviousEntry) {
            $previousEntry = $previousEntriesByKey[$entryKey]
            $savedGroupId = [guid]$previousEntry.roleAssignableSecurityGroupObjectId

            # Check identity BEFORE making this role assignment.
            if ($savedGroupId -ne $resolvedGroupId) {
                throw (
                    (
                        "Group object ID mismatch for role '{0}', group '{1}'. " +
                        "Previous output contains '{2}', but Entra ID returned '{3}'. " +
                        "No assignment was submitted for this entry. " +
                        "The output file has not been replaced."
                    ) -f
                    $entry.RoleName,
                    $entry.RoleAssignableSecurityGroupName,
                    $savedGroupId,
                    $resolvedGroupId
                )
            }
        }

        $assignmentParameters = @{
            GroupId          = $resolvedGroupId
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

        # An existing assignment or accepted request counts as success.
        $deploymentEntries.Add(
            [pscustomobject][ordered]@{
                roleName                            = $entry.RoleName
                roleTemplateId                      = $entry.RoleDefinitionId.ToString('D')
                securityGroupName                   = $entry.RoleAssignableSecurityGroupName
                assignmentType                      = $entry.AssignmentType
                roleAssignableSecurityGroupName     = $entry.RoleAssignableSecurityGroupName
                roleAssignableSecurityGroupObjectId = $resolvedGroupId.ToString('D')
            }
        )

        if (-not $hasPreviousEntry) {
            Write-Warning (
                ("New deployment entry: role '{0}', group '{1}', assignment '{2}'.") -f
                $entry.RoleName,
                $entry.RoleAssignableSecurityGroupName,
                $entry.AssignmentType
            )
        }
    }

    # Replace the output only after every input entry succeeds.
    Save-PimJsonArray `
        -Path $resolvedOutputPath `
        -Entries ($deploymentEntries.ToArray())

    Write-Host (
        [Environment]::NewLine +
        "All entries were processed successfully. Saved snapshot: $resolvedOutputPath"
    ) -ForegroundColor Green
}
finally {
    Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null
}