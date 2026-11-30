[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GovernanceTenantFqdn,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GdapGroupDefinition,

    [string]$CurrentIamGroups,

    [Parameter(Mandatory)]
    [ValidateSet('Entwicklung', 'Integration', 'Produktion')]
    [string]$Stage,

    [ValidateNotNullOrEmpty()]
    [string]$OutputPath = (Get-Location).Path,

    [string]$OutputFile,

    # Overwrites the requirement, that objectIds of role-assignable security groups must match between deployment source and the security group definition. Usable for tests only.
    [switch]$OverwriteSecurityGroupIds
)

$ErrorActionPreference = 'Stop'

# https://bankenit.atlassian.net/wiki/spaces/ZIAMDOKU/pages/245389176/ZIAM+REST+API+Dokumentation#Bitmasken
$WirkendeUmgebung = @{
    "Entwicklung" = "1"
    "Integration" = "2"
    "Produktion" = "4"
}

function Read-JsonFile {
    param (
        [Parameter(Mandatory)]
        [string]$Path
    )

    $content = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop
    $content | ConvertFrom-Json -ErrorAction Stop
}

$groups = [System.Collections.Generic.List[object]]::new()

# Compare names and IDs case-insensitively.
$byId = [System.Collections.Generic.Dictionary[string, object]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)
$byName = [System.Collections.Generic.Dictionary[string, object]]::new(
    [System.StringComparer]::OrdinalIgnoreCase
)

function Add-IamGroup {
    param (
        [Parameter(Mandatory)]
        [object]$Group,

        [switch]$PreserveExisting
    )

    $id = [string]$Group.roleAssignableSecurityGroupObjectId
    $name = [string]$Group.roleAssignableSecurityGroupName
    $tenant = [string]$Group.roleAssignableSecurityGroupSourceTenant

    if( -not $OverwriteSecurityGroupIds ){
        if ([string]::IsNullOrWhiteSpace($id) ) {
            throw 'Every group must have a nonempty roleAssignableSecurityGroupObjectId.'
        }
    }

    if ([string]::IsNullOrWhiteSpace($name) -or
        [string]::IsNullOrWhiteSpace($tenant)) {
        throw 'Every group must have a nonempty roleAssignableSecurityGroupName, and roleAssignableSecurityGroupSourceTenant.'
    }

    if ($byName.ContainsKey($name)) {
        $existing = $byName[$name]

        if (-not [string]::Equals(
            [string]$existing.roleAssignableSecurityGroupObjectId,
            $id,
            [System.StringComparison]::OrdinalIgnoreCase
        )) {
            if (-not $OverwriteSecurityGroupIds) {
                throw "Identity conflict: group '$name' has different object IDs: '$($existing.roleAssignableSecurityGroupObjectId)' and '$id'."
            }

            # Do not assign an ID already indexed to a different group.
            if ($byId.ContainsKey($id) -and -not [string]::Equals(
                [string]$byId[$id].roleAssignableSecurityGroupName,
                $name,
                [System.StringComparison]::OrdinalIgnoreCase
            )) {
                throw "Identity conflict: object ID '$id' already belongs to '$($byId[$id].roleAssignableSecurityGroupName)'."
            }

            # Update every retained entry with this name, including duplicates.
            foreach ($entry in $groups) {
                if ([string]::Equals(
                    [string]$entry.roleAssignableSecurityGroupName,
                    $name,
                    [System.StringComparison]::OrdinalIgnoreCase
                )) {
                    $oldId = [string]$entry.roleAssignableSecurityGroupObjectId

                    # Remove the stale index only if it belongs to this group.
                    if ($byId.ContainsKey($oldId) -and [string]::Equals(
                        [string]$byId[$oldId].roleAssignableSecurityGroupName,
                        $name,
                        [System.StringComparison]::OrdinalIgnoreCase
                    )) {
                        [void]$byId.Remove($oldId)
                    }

                    $entry.roleAssignableSecurityGroupObjectId = $id
                    Write-Verbose "OVERWRITE: '$name' - '$oldId' -> '$id'"
                }
            }

            $byId[$id] = $existing
        }

        # Keep existing properties instead of adding generated defaults.
        # Existing input entries still continue through PreserveExisting.
        if (-not $PreserveExisting) {
            return
        }
    }

    if ($byId.ContainsKey($id)) {
        $existing = $byId[$id]

        foreach ($property in @(
            'roleAssignableSecurityGroupName'
            'roleAssignableSecurityGroupObjectId'
            'roleAssignableSecurityGroupSourceTenant'
        )) {
            $existingValue = [string]$existing.$property
            $incomingValue = [string]$Group.$property

            if (-not [string]::Equals(
                $existingValue,
                $incomingValue,
                [System.StringComparison]::OrdinalIgnoreCase
            )) {

                if( ($property -eq 'roleAssignableSecurityGroupObjectId') -and
                    ($false -eq $OverwriteSecurityGroupIds)
                ){
                    throw "Identity conflict for object ID '$id': '$property' differs ('$existingValue' versus '$incomingValue')."
                }      
            }
        }

        # Retain all entries read from CurrentIamGroups, including duplicates.
        if ($PreserveExisting) {
            $groups.Add($Group)
        }

        # Do not replace the existing object with generated defaults.
        return
    }

    $groups.Add($Group)
    $byId[$id] = $Group
    $byName[$name] = $Group

    if (-not $PreserveExisting) {
        Write-Warning "New IAM group added: '$name' (Object ID: '$id', Tenant: '$tenant'). Review and complete its descriptions before importing the output into IAM."
    }
}

# Existing entries retain their properties, values, and ordering.
if (-not [string]::IsNullOrWhiteSpace($CurrentIamGroups)) {
    $currentGroups = @(Read-JsonFile -Path $CurrentIamGroups)

    foreach ($group in $currentGroups) {
        Add-IamGroup -Group $group -PreserveExisting
    }
}

$definitions = @(Read-JsonFile -Path $GdapGroupDefinition)

foreach ($definition in $definitions) {
    $group = [pscustomobject][ordered]@{
        roleAssignableSecurityGroupName         = $definition.roleAssignableSecurityGroupName
        roleAssignableSecurityGroupObjectId     = $definition.roleAssignableSecurityGroupObjectId
        roleAssignableSecurityGroupSourceTenant = $GovernanceTenantFqdn
        'Technische Funktionsrollen'            = @()
        # CSV Values
        'entraTenant' = $GovernanceTenantFqdn
        'IT_Servicegruppe' = 'SCM000000070680'
        'Nutzender_IT_Service' = 'SCM000000070680'
        'Name' = $definition.roleAssignableSecurityGroupName
        'Namen_ueberschreiben' = 1
        'Fachbeschreibung' = ''
        'Technische_Beschreibung' = ''
        'Begruendung_der_Bestellung' = 'Neuanlage Rechtegruppe für Entra ID Governance Tenant'
        'Art_des_Zugriffs' = 1 #unklares value mapping
        'Wirkende_Umgebungen' = $WirkendeUmgebung[$Stage] # https://bankenit.atlassian.net/wiki/spaces/ZIAMDOKU/pages/245389176/ZIAM+REST+API+Dokumentation#Bitmasken
        'Dokumentationsort_atomare_Rechte' = 'CCK' # Template Value 'CCK'
        'Hinweis_atomare_Rechte' = ''
        'Kennzeichen' = 1 # Priviligiert
        'Begruendung_nicht_privilegiert' = ''
        'ComplianceCheck_im_Aufbau' = 1
        'ComplianceCheck_Generate' = ''
        'applicationID' = ''

    }

    Add-IamGroup -Group $group
}

if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    #$timestamp = Get-Date -Format 'yyyyMMdd'
    $OutputFile = "${GovernanceTenantFqdn}_IAM_Gdap_SecurityGroups.json"
}

# Serialize before creating any output directory or file.
$jsonParameters = @{
    InputObject = $groups.ToArray()
    Depth       = 100
}
$json = ConvertTo-Json @jsonParameters

if (-not (Test-Path -LiteralPath $OutputPath -PathType Container)) {
    $directoryParameters = @{
        Path        = $OutputPath
        ItemType    = 'Directory'
        Force       = $true
        ErrorAction = 'Stop'
    }
    New-Item @directoryParameters | Out-Null
}

$outputFilePath = Join-Path -Path $OutputPath -ChildPath $OutputFile

$writeParameters = @{
    LiteralPath = $outputFilePath
    Value       = $json
    Encoding    = 'UTF8'
    ErrorAction = 'Stop'
}
Set-Content @writeParameters

Write-Verbose "Exported $($groups.Count) IAM groups to '$outputFilePath'."
$outputFilePath