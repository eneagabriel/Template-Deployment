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
    foreach ($propertyName in $requiredProperties) {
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

    # Preserve configuration metadata, including properties unknown to this script.
    $outputEntry = [ordered]@{}

    foreach ($property in $entry.PSObject.Properties) {
        $outputEntry[$property.Name] = $property.Value
    }

    $outputEntry['roleAssignableSecurityGroupName'] = $targetGroup.DisplayName
    $outputEntry['roleAssignableSecurityGroupObjectId'] = $targetGroup.Id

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