#Requires -Version 7.2
#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $TenantFqdn,

    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string] $GdapPimRoleConfiguration,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string] $OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptCmdlet = $PSCmdlet
$graphBase = 'https://graph.microsoft.com/v1.0'

$groupCache = @{}
$adminUnitCache = @{}
$adminUnitMemberCache = @{}
$createdObjectIds = [System.Collections.Generic.HashSet[string]]::new()
$results = [System.Collections.Generic.List[object]]::new()

# Mutable state shared with helper functions.
$deploymentState = @{
    Complete = $true
}

function Get-GraphStatusCode {
    param(
        [Parameter(Mandatory)]
        [System.Management.Automation.ErrorRecord] $ErrorRecord
    )

    $exception = $ErrorRecord.Exception

    foreach ($propertyName in @('ResponseStatusCode', 'StatusCode')) {
        $property = $exception.PSObject.Properties[$propertyName]

        if ($property -and $null -ne $property.Value) {
            try {
                return [int] $property.Value
            }
            catch {
                # Try the next available representation.
            }
        }
    }

    $responseProperty = $exception.PSObject.Properties['Response']

    if ($responseProperty -and $responseProperty.Value) {
        $statusProperty = $responseProperty.Value.PSObject.Properties['StatusCode']

        if ($statusProperty -and $null -ne $statusProperty.Value) {
            return [int] $statusProperty.Value
        }
    }

    # Fallback for SDK versions exposing HTTP status in the error text.
    $text = $ErrorRecord.ToString()

    if ($ErrorRecord.ErrorDetails) {
        $text += ' ' + $ErrorRecord.ErrorDetails.Message
    }

    if ($text -match '(?i)(?:HTTP/\S+\s+|Status(?:Code)?\s*[:=]\s*)(400|404|429)\b') {
        return [int] $Matches[1]
    }

    return $null
}

function Invoke-Graph {
    param(
        [Parameter(Mandatory)]
        [ValidateSet('GET', 'POST')]
        [string] $Method,

        [Parameter(Mandatory)]
        [string] $Uri,

        [object] $Body,

        [string[]] $ReferencedObjectIds = @()
    )

    $requestParameters = @{
        Method      = $Method
        Uri         = $Uri
        OutputType  = 'PSObject'
        ErrorAction = 'Stop'
    }

    if ($PSBoundParameters.ContainsKey('Body')) {
        $requestParameters.Body = ConvertTo-Json -InputObject $Body -Depth 20 -Compress
        $requestParameters.ContentType = 'application/json'
    }

    $referencesNewObject = $false

    foreach ($objectId in $ReferencedObjectIds) {
        if ($createdObjectIds.Contains($objectId)) {
            $referencesNewObject = $true
            break
        }
    }

    $maximumAttempts = 7

    for ($attempt = 1; $attempt -le $maximumAttempts; $attempt++) {
        try {
            return Invoke-MgGraphRequest @requestParameters
        }
        catch {
            $status = Get-GraphStatusCode -ErrorRecord $_
            $errorText = $_.ToString()

            if ($_.ErrorDetails) {
                $errorText += ' ' + $_.ErrorDetails.Message
            }

            # Some dependent Graph operations report a missing object as HTTP 400.
            $notFound = $status -eq 404 -or (
                $status -eq 400 -and
                $errorText -match '(?i)ResourceNotFound|does not exist|not found'
            )

            $eventualConsistencyFailure = $referencesNewObject -and $notFound
            $throttled = $status -eq 429

            if (
                $attempt -eq $maximumAttempts -or
                -not ($eventualConsistencyFailure -or $throttled)
            ) {
                throw
            }

            $delay = [int] [Math]::Min(60, [Math]::Pow(2, $attempt))

            Write-Host (
                "Graph returned HTTP {0}. Retrying {1} {2} in {3} seconds." -f
                $status, $Method, $Uri, $delay
            )

            # Retry the desired operation; do not poll the new object.
            Start-Sleep -Seconds $delay
        }
    }
}

function Get-GraphCollection {
    param(
        [Parameter(Mandatory)]
        [string] $Uri,

        [string[]] $ReferencedObjectIds = @()
    )

    while ($Uri) {
        $requestParameters = @{
            Method              = 'GET'
            Uri                 = $Uri
            ReferencedObjectIds = $ReferencedObjectIds
        }

        $page = Invoke-Graph @requestParameters

        foreach ($item in $page.value) {
            $item
        }

        $nextLink = $page.PSObject.Properties['@odata.nextLink']
        $Uri = if ($nextLink) { [string] $nextLink.Value } else { $null }
    }
}

function Get-DisplayNameQueryUri {
    param(
        [Parameter(Mandatory)]
        [string] $Resource,

        [Parameter(Mandatory)]
        [string] $DisplayName,

        [Parameter(Mandatory)]
        [string] $Select
    )

    $escapedName = $DisplayName.Replace("'", "''")
    $filter = [Uri]::EscapeDataString("displayName eq '$escapedName'")

    return '{0}/{1}?$filter={2}&$select={3}' -f
        $graphBase, $Resource, $filter, $Select
}

function Get-OrCreateGroup {
    param(
        [Parameter(Mandatory)]
        [string] $DisplayName,

        [Parameter(Mandatory)]
        [bool] $RoleAssignable
    )

    if ($groupCache.ContainsKey($DisplayName)) {
        $group = $groupCache[$DisplayName]

        if ($group.RoleAssignable -ne $RoleAssignable) {
            throw "Group '$DisplayName' is used as both a target and a source group."
        }

        return $group
    }

    $queryParameters = @{
        Resource    = 'groups'
        DisplayName = $DisplayName
        Select      = 'id,displayName,securityEnabled,mailEnabled,isAssignableToRole,membershipTypes'
    }

    $uri = Get-DisplayNameQueryUri @queryParameters
    $matchingGroups = @(Get-GraphCollection -Uri $uri)

    if ($matchingGroups.Count -gt 1) {
        throw "Multiple groups have displayName '$DisplayName'. Resolve the ambiguity before deployment."
    }

    if ($matchingGroups.Count -eq 1) {
        $existing = $matchingGroups[0]
        $roleProperty = $existing.PSObject.Properties['isAssignableToRole']
        $existingRoleAssignable = [bool] (
            $roleProperty -and $roleProperty.Value -eq $true
        )

        if (-not $existing.securityEnabled -or $existing.mailEnabled) {
            throw "Group '$DisplayName' must be a non-mail-enabled security group."
        }


        $membershipTypesProperty = $existing.PSObject.Properties['membershipTypes']
        $membershipTypes = @()

        if ($membershipTypesProperty -and $null -ne $membershipTypesProperty.Value) {
            $membershipTypes = @($membershipTypesProperty.Value)
        }

        if ($membershipTypes -contains 'DynamicMembership') {
            throw "Group '$DisplayName' must use assigned membership, not dynamic membership."
        }


        if ($existingRoleAssignable -ne $RoleAssignable) {
            throw (
                "Group '$DisplayName' has an incompatible isAssignableToRole value. " +
                'This property cannot be changed after creation.'
            )
        }

        $group = [pscustomobject]@{
            Id             = [string] $existing.id
            DisplayName    = [string] $existing.displayName
            RoleAssignable = $RoleAssignable
        }

        if ($RoleAssignable) {
            # Existing PIM targets must not be in a restricted administrative unit.
            # This check is cached along with the group lookup.
            $membershipUri =
                '{0}/groups/{1}/memberOf/microsoft.graph.administrativeUnit?$select=id,displayName,isMemberManagementRestricted' -f
                $graphBase, $group.Id

            $administrativeUnits = @(Get-GraphCollection -Uri $membershipUri)

            foreach ($unit in $administrativeUnits) {
                if ($unit.isMemberManagementRestricted -eq $true) {
                    throw (
                        "Target group '$DisplayName' belongs to restricted administrative " +
                        "unit '$($unit.displayName)'. A PIM target must remain outside restricted units."
                    )
                }
            }
        }

        Write-Host "Using existing group '$DisplayName' ($($group.Id))."
    }
    else {
        $group = [pscustomobject]@{
            Id             = $null
            DisplayName    = $DisplayName
            RoleAssignable = $RoleAssignable
        }

        if ($scriptCmdlet.ShouldProcess(
            $DisplayName,
            "Create security group; isAssignableToRole=$RoleAssignable"
        )) {
            $body = @{
                displayName     = $DisplayName
                mailEnabled     = $false
                mailNickname    = 'gdap-' + [Guid]::NewGuid().ToString('N')
                securityEnabled = $true
            }

            # Only supply this property when creating a role-assignable target.
            if ($RoleAssignable) {
                $body['isAssignableToRole'] = $true
            }

            $created = Invoke-Graph -Method POST -Uri "$graphBase/groups" -Body $body
            $group.Id = [string] $created.id

            if ([string]::IsNullOrWhiteSpace($group.Id)) {
                throw "Graph did not return an object ID when creating group '$DisplayName'."
            }

            $null = $createdObjectIds.Add($group.Id)

            Write-Verbose "Created group '$DisplayName' ($($group.Id))."

        }
        else {
            $deploymentState.Complete = $false
        }
    }

    $groupCache[$DisplayName] = $group
    return $group
}

function Get-OrCreateRestrictedAdminUnit {
    param(
        [Parameter(Mandatory)]
        [string] $DisplayName
    )

    if ($adminUnitCache.ContainsKey($DisplayName)) {
        return $adminUnitCache[$DisplayName]
    }

    $queryParameters = @{
        Resource    = 'directory/administrativeUnits'
        DisplayName = $DisplayName
        Select      = 'id,displayName,isMemberManagementRestricted,membershipType'
    }

    $uri = Get-DisplayNameQueryUri @queryParameters
    $matchingUnits = @(Get-GraphCollection -Uri $uri)

    if ($matchingUnits.Count -gt 1) {
        throw "Multiple administrative units have displayName '$DisplayName'. Resolve the ambiguity before deployment."
    }

    if ($matchingUnits.Count -eq 1) {
        $existing = $matchingUnits[0]

        if ($existing.isMemberManagementRestricted -ne $true) {
            throw "Administrative unit '$DisplayName' exists but is not restricted."
        }


        $membershipTypeProperty = $existing.PSObject.Properties['membershipType']

        if (
            $membershipTypeProperty -and
            $membershipTypeProperty.Value -eq 'Dynamic'
        ) {
            throw "Administrative unit '$DisplayName' must use assigned membership."
        }


        $adminUnit = [pscustomobject]@{
            Id          = [string] $existing.id
            DisplayName = [string] $existing.displayName
        }

        Write-Host (
            "Using existing restricted administrative unit '$DisplayName' ($($adminUnit.Id))."
        )
    }
    else {
        $adminUnit = [pscustomobject]@{
            Id          = $null
            DisplayName = $DisplayName
        }

        if ($scriptCmdlet.ShouldProcess(
            $DisplayName,
            'Create restricted management administrative unit'
        )) {
            $requestParameters = @{
                Method = 'POST'
                Uri    = "$graphBase/directory/administrativeUnits"
                Body   = @{
                    displayName                  = $DisplayName
                    isMemberManagementRestricted = $true
                }
            }

            $created = Invoke-Graph @requestParameters
            $adminUnit.Id = [string] $created.id

            if ([string]::IsNullOrWhiteSpace($adminUnit.Id)) {
                throw "Graph did not return an object ID when creating administrative unit '$DisplayName'."
            }

            $null = $createdObjectIds.Add($adminUnit.Id)

            # A newly created unit is empty. No lookup/polling is necessary.
            $adminUnitMemberCache[$adminUnit.Id] =
                [System.Collections.Generic.HashSet[string]]::new()

            Write-Host (
                "Created restricted administrative unit '$DisplayName' ($($adminUnit.Id))."
            )
        }
        else {
            $deploymentState.Complete = $false
        }
    }

    $adminUnitCache[$DisplayName] = $adminUnit
    return $adminUnit
}

function Ensure-AdminUnitMembership {
    param(
        [Parameter(Mandatory)]
        [object] $AdminUnit,

        [Parameter(Mandatory)]
        [object] $Group
    )

    $target = "$($Group.DisplayName) -> $($AdminUnit.DisplayName)"
    $action = 'Add source group to restricted management administrative unit'

    if (-not $AdminUnit.Id -or -not $Group.Id) {
        # Creation was skipped, usually because of -WhatIf.
        $deploymentState.Complete = $false
        $null = $scriptCmdlet.ShouldProcess($target, $action)
        return
    }

    if (-not $adminUnitMemberCache.ContainsKey($AdminUnit.Id)) {
        $memberIds = [System.Collections.Generic.HashSet[string]]::new()
        $uri = '{0}/directory/administrativeUnits/{1}/members?$select=id' -f
            $graphBase, $AdminUnit.Id

        foreach ($member in Get-GraphCollection -Uri $uri) {
            $null = $memberIds.Add([string] $member.id)
        }

        $adminUnitMemberCache[$AdminUnit.Id] = $memberIds
    }

    $members = $adminUnitMemberCache[$AdminUnit.Id]

    if ($members.Contains($Group.Id)) {
        Write-Host (
            "Group '$($Group.DisplayName)' is already protected by '$($AdminUnit.DisplayName)'."
        )
        return
    }

    if ($scriptCmdlet.ShouldProcess($target, $action)) {
        $requestParameters = @{
            Method = 'POST'
            Uri    = '{0}/directory/administrativeUnits/{1}/members/$ref' -f
                $graphBase, $AdminUnit.Id
            Body   = @{
                '@odata.id' = "$graphBase/groups/$($Group.Id)"
            }
            ReferencedObjectIds = @($AdminUnit.Id, $Group.Id)
        }

        $null = Invoke-Graph @requestParameters
        $null = $members.Add($Group.Id)

        Write-Host (
            "Protected group '$($Group.DisplayName)' with '$($AdminUnit.DisplayName)'."
        )
    }
    else {
        $deploymentState.Complete = $false
    }
}

# Validate input and output paths before making any changes.
$inputFullPath = (Resolve-Path -LiteralPath $GdapPimRoleConfiguration).ProviderPath

$outputFullPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $OutputPath
)

if ([System.IO.Directory]::Exists($outputFullPath)) {
    $outputFileName =
        [System.IO.Path]::GetFileNameWithoutExtension($inputFullPath) +
        '.deployed.json'

    $outputFullPath = Join-Path -Path $outputFullPath -ChildPath $outputFileName
}
elseif ($OutputPath -match '[\\/]$') {
    throw "Output directory '$outputFullPath' does not exist."
}

$outputDirectory = [System.IO.Path]::GetDirectoryName($outputFullPath)

if (-not [System.IO.Directory]::Exists($outputDirectory)) {
    throw "Output directory '$outputDirectory' does not exist."
}

if ($inputFullPath -eq $outputFullPath) {
    throw 'Input and output paths must be different.'
}

Write-Verbose "Deployment output path: $outputFullPath"

$configuration = @(
    Get-Content -LiteralPath $inputFullPath -Raw |
        ConvertFrom-Json -ErrorAction Stop
)

if ($configuration.Count -eq 0) {
    throw 'The configuration must contain at least one entry.'
}

$requiredProperties = @(
    'roleAssignableSecurityGroupName'
    'eligibleAssignmentSecurityGroupName'
    'activeAssignmentSecurityGroupName'
    'restrictedAdminUnitDisplayName'
)

$groupPurposes = @{}

foreach ($entry in $configuration) {
    if ($null -eq $entry -or $entry -isnot [pscustomobject]) {
        throw 'Each configuration entry must be a JSON object.'
    }

    foreach ($propertyName in $requiredProperties) {
        $property = $entry.PSObject.Properties[$propertyName]

        if (
            -not $property -or
            $property.Value -isnot [string] -or
            [string]::IsNullOrWhiteSpace($property.Value)
        ) {
            throw "Each configuration entry requires a nonempty string property '$propertyName'."
        }
    }

    # Validate shared group names across the entire configuration before writing.
    foreach ($propertyName in $requiredProperties[0..2]) {
        $groupName = [string] $entry.$propertyName
        $purpose = if ($propertyName -eq 'roleAssignableSecurityGroupName') {
            'Target'
        }
        else {
            'Source'
        }

        if (
            $groupPurposes.ContainsKey($groupName) -and
            $groupPurposes[$groupName] -ne $purpose
        ) {
            throw "Group '$groupName' is configured as both a target and a source."
        }

        $groupPurposes[$groupName] = $purpose
    }
}

$connectParameters = @{
    TenantId     = $TenantFqdn
    Scopes       = @(
        'Group.ReadWrite.All'
        'RoleManagement.ReadWrite.Directory'
        'AdministrativeUnit.ReadWrite.All'
    )
    ContextScope = 'Process'
    NoWelcome    = $true
    ErrorAction  = 'Stop'
}

# Authentication and read operations still occur under -WhatIf.
$null = Connect-MgGraph @connectParameters


foreach ($entry in $configuration) {
    Write-Host ("*"*50)
    Write-Host "Processing target '$($entry.roleAssignableSecurityGroupName)'."

    $groupParameters = @{
        DisplayName    = $entry.roleAssignableSecurityGroupName
        RoleAssignable = $true
    }
    $targetGroup = Get-OrCreateGroup @groupParameters

    $adminUnitParameters = @{
        DisplayName = $entry.restrictedAdminUnitDisplayName
    }
    $adminUnit = Get-OrCreateRestrictedAdminUnit @adminUnitParameters

    $groupParameters = @{
        DisplayName    = $entry.eligibleAssignmentSecurityGroupName
        RoleAssignable = $false
    }
    $eligibleGroup = Get-OrCreateGroup @groupParameters

    $groupParameters.DisplayName = $entry.activeAssignmentSecurityGroupName
    $activeGroup = Get-OrCreateGroup @groupParameters


    # Only source groups are placed in the restricted administrative unit.
    $membershipParameters = @{
        AdminUnit = $adminUnit
        Group     = $eligibleGroup
    }
    Ensure-AdminUnitMembership @membershipParameters

    $membershipParameters.Group = $activeGroup
    Ensure-AdminUnitMembership @membershipParameters

    # Preserve configuration metadata, including properties unknown to this script.
    $outputEntry = [ordered]@{}

    foreach ($property in $entry.PSObject.Properties) {
        $outputEntry[$property.Name] = $property.Value
    }

    $outputEntry['roleAssignableSecurityGroupName'] = $targetGroup.DisplayName
    $outputEntry['roleAssignableSecurityGroupObjectId'] = $targetGroup.Id

    $outputEntry['eligibleAssignmentSecurityGroupName'] = $eligibleGroup.DisplayName
    $outputEntry['eligibleAssignmentSecurityGroupObjectId'] = $eligibleGroup.Id

    $outputEntry['activeAssignmentSecurityGroupName'] = $activeGroup.DisplayName
    $outputEntry['activeAssignmentSecurityGroupObjectId'] = $activeGroup.Id

    $outputEntry['restrictedAdminUnitDisplayName'] = $adminUnit.DisplayName
    $outputEntry['restrictedAdminUnitObjectId'] = $adminUnit.Id

    $results.Add([pscustomobject] $outputEntry)
}

if (-not $deploymentState.Complete) {
    if ($WhatIfPreference) {
        $null = $scriptCmdlet.ShouldProcess(
            $outputFullPath,
            'Export completed deployment configuration as JSON'
        )
    }
    else {
        Write-Warning (
            'One or more required changes were declined. ' +
            'The deployment JSON was not written.'
        )
    }
}
elseif ($scriptCmdlet.ShouldProcess(
    $outputFullPath,
    'Export completed deployment configuration as JSON'
)) {
    # Always export an array, including configurations containing one entry.
    $json = ConvertTo-Json -InputObject $results.ToArray() -Depth 100

    $temporaryPath = Join-Path $outputDirectory (
        '.gdap-deployment-' + [Guid]::NewGuid().ToString('N') + '.tmp'
    )

    try {
        $encoding = [System.Text.UTF8Encoding]::new($false)
        [System.IO.File]::WriteAllText($temporaryPath, $json, $encoding)

        # Replace only after the complete JSON has been written successfully.
        [System.IO.File]::Move($temporaryPath, $outputFullPath, $true)

        Write-Host "Saved deployment configuration to '$outputFullPath'."
    }
    finally {
        if ([System.IO.File]::Exists($temporaryPath)) {
            [System.IO.File]::Delete($temporaryPath)
        }
    }
}

# Emit all entries only after processing has completed successfully.
$results.ToArray()