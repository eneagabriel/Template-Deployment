[CmdletBinding()]
param (
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$GovernanceTenantFqdn,

    [Parameter(Mandatory)]
    [ValidateSet('Entwicklung', 'Integration', 'Produktion')]
    [string]$Stage,

    [Parameter(Mandatory)]
    [string]$GdapGroupDefinition,

    [Parameter(Mandatory)]
    [string]$IamSecurityGroupDefinition,

    [string]$CurrentIamTfr,

    [string]$OutputPath = (Get-Location).Path,

    [string]$OutputFile
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Read-JsonFile {
    param (
        [Parameter(Mandatory)]
        [string]$Path
    )

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "JSON file not found: '$Path'."
    }

    $content = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $parsed = ConvertFrom-Json -InputObject $content -NoEnumerate -ErrorAction Stop

    if ($null -eq $parsed) {
        throw "JSON file '$Path' contains no data."
    }

    # Preserve JSON arrays, including empty and single-element arrays.
    return ,$parsed
}

function Get-RequiredString {
    param (
        [Parameter(Mandatory)]
        [object]$Object,

        [Parameter(Mandatory)]
        [string]$Property,

        [Parameter(Mandatory)]
        [string]$Context
    )

    $member = $Object.PSObject.Properties[$Property]

    if ($null -eq $member -or
        $member.Value -isnot [string] -or
        [string]::IsNullOrWhiteSpace($member.Value)) {
        throw "$Context requires a nonempty string property '$Property'."
    }

    $member.Value
}

function Get-Komponente {
    param (
        [Parameter(Mandatory)]
        [string]$GroupName
    )

    if ($GroupName.StartsWith('GDAP-Bnk-', [StringComparison]::Ordinal)) {
        return 'GDAP-Banken'
    }

    if ($GroupName.StartsWith('GDAP-Rss-', [StringComparison]::Ordinal)) {
        return 'GDAP-Ressourcen'
    }

    if ($GroupName.StartsWith('GDAP-Atr-', [StringComparison]::Ordinal)) {
        return 'GDAP-Inhouse'
    }

    throw "Unsupported group-name prefix: '$GroupName'."
}

function Add-CalculatedRoleName {
    param (
        [Parameter(Mandatory)]
        [object]$Role,

        [Parameter(Mandatory)]
        [object]$Defaults
    )

    $key = Get-RequiredString $Role 'Serviceinterne_Rolle' 'Role'
    $context = "Role '$key'"

    $komponente = Get-RequiredString $Role 'Komponente' $context
    $environment = Get-RequiredString $Role 'Wirkende_Umgebung' $context

    if ($null -ne $Role.PSObject.Properties['Funktionsbeschreibung']) {
        $functionDescription = Get-RequiredString $Role 'Funktionsbeschreibung' $context
    }
    else {
        $functionDescription = Get-RequiredString $Defaults 'Funktionsbeschreibung' 'DefaultValues'
    }

    if ($null -ne $Role.PSObject.Properties['Zeitraum_der_Rechtevergabe']) {
        $assignmentPeriod = Get-RequiredString $Role 'Zeitraum_der_Rechtevergabe' $context
    }
    else {
        $assignmentPeriod = Get-RequiredString $Defaults 'Zeitraum_der_Rechtevergabe' 'DefaultValues'
    }

    $properties = [ordered]@{
        Name = 'AzureAD_{0}_{1}_{2}_{3}_{4}' -f
            $komponente,
            $functionDescription,
            $key,
            $assignmentPeriod,
            $environment
    }

    foreach ($property in $Role.PSObject.Properties) {
        if ($property.Name -ine 'Name') {
            $properties[$property.Name] = $property.Value
        }
    }

    [pscustomobject]$properties
}

function Get-MemberIdentity {
    param (
        [Parameter(Mandatory)]
        [object]$Member,

        [Parameter(Mandatory)]
        [string]$Context
    )

    $identity = [ordered]@{
        displayName = ''
        objectId    = ''
    }

    foreach ($propertyName in 'displayName', 'objectId') {
        $property = $Member.PSObject.Properties[$propertyName]

        if ($null -ne $property -and $null -ne $property.Value) {
            if ($property.Value -isnot [string]) {
                throw "$Context property '$propertyName' must be a string."
            }

            $identity[$propertyName] = $property.Value
        }
    }

    if ([string]::IsNullOrWhiteSpace($identity['displayName']) -and
        [string]::IsNullOrWhiteSpace($identity['objectId'])) {
        throw "$Context requires a nonempty displayName or objectId."
    }

    [pscustomobject]$identity
}

function ConvertTo-RoleMembers {
    param (
        [Parameter(Mandatory)]
        [object]$Role,

        [Parameter(Mandatory)]
        [Collections.Generic.Dictionary[string, object]]$IamByName
    )

    $key = Get-RequiredString $Role 'Serviceinterne_Rolle' 'Role'
    $context = "Role '$key'"

    $membersProperty = $Role.PSObject.Properties['members']
    $legacyNameProperty = $Role.PSObject.Properties['roleAssignableSecurityGroupName']
    $legacyIdProperty = $Role.PSObject.Properties['roleAssignableSecurityGroupObjectId']

    $hasLegacyProperties = (
        $null -ne $legacyNameProperty -or
        $null -ne $legacyIdProperty
    )

    if ($null -ne $membersProperty) {
        if ($hasLegacyProperties) {
            throw "$context contains both members and legacy group properties. Remove the legacy properties to avoid ambiguity."
        }

        if ($membersProperty.Value -isnot [array]) {
            throw "$context requires members to be a JSON array."
        }

        $members = @($membersProperty.Value)
    }
    elseif ($hasLegacyProperties) {
        # Migrate entries generated by the previous script.
        $name = Get-RequiredString $Role 'roleAssignableSecurityGroupName' $context
        $id = Get-RequiredString $Role 'roleAssignableSecurityGroupObjectId' $context

        $members = @(
            [pscustomobject][ordered]@{
                displayName = $name
                objectId    = $id
            }
        )
    }
    else {
        throw "$context requires members or both legacy group properties."
    }

    for ($index = 0; $index -lt $members.Count; $index++) {
        $member = $members[$index]
        $memberContext = "$context member at index $index"

        if ($null -eq $member) {
            throw "$memberContext must not be null."
        }

        $identity = Get-MemberIdentity -Member $member -Context $memberContext
        $displayName = $identity.displayName
        $objectId = $identity.objectId

        if ($displayName.StartsWith('GDAP-', [StringComparison]::Ordinal)) {
            if ([string]::IsNullOrWhiteSpace($objectId)) {
                throw "$memberContext ('$displayName') requires objectId."
            }

            if (-not $IamByName.ContainsKey($displayName)) {
                throw "$memberContext ('$displayName') has no exact match in the IAM input."
            }

            $expectedId = $IamByName[$displayName].roleAssignableSecurityGroupObjectId

            if (-not [string]::Equals(
                $objectId,
                $expectedId,
                [StringComparison]::Ordinal
            )) {
                throw "$memberContext ('$displayName') has an objectId that differs from the IAM input."
            }
        }
    }

    # Apply the schema change only after all members pass validation.
    $memberParameters = @{
        InputObject   = $Role
        MemberType    = 'NoteProperty'
        Name          = 'members'
        Value         = @($members)
        Force         = $true
    }
    Add-Member @memberParameters

    $Role.PSObject.Properties.Remove('roleAssignableSecurityGroupName')
    $Role.PSObject.Properties.Remove('roleAssignableSecurityGroupObjectId')
}


# Normalize Stage because ValidateSet accepts case-insensitive input.
$Stage = switch ($Stage) {
    'Entwicklung' { 'Entwicklung' }
    'Integration' { 'Integration' }
    'Produktion'  { 'Produktion' }
}

if ([string]::IsNullOrWhiteSpace($OutputFile)) {
    $OutputFile = "$($GovernanceTenantFqdn)_IAM_TFR.json"
}

if ([IO.Path]::GetFileName($OutputFile) -cne $OutputFile) {
    throw 'OutputFile must be a filename, not a path. Use OutputPath for the directory.'
}

$gdapGroups = Read-JsonFile -Path $GdapGroupDefinition
$iamGroups = Read-JsonFile -Path $IamSecurityGroupDefinition

# Ordinal dictionaries enforce exact, case-sensitive matches.
$iamByName = [Collections.Generic.Dictionary[string, object]]::new(
    [StringComparer]::Ordinal
)
$iamIds = [Collections.Generic.HashSet[string]]::new(
    [StringComparer]::Ordinal
)

foreach ($group in @($iamGroups)) {
    $name = Get-RequiredString $group 'roleAssignableSecurityGroupName' 'IAM group'
    $id = Get-RequiredString $group 'roleAssignableSecurityGroupObjectId' "IAM group '$name'"

    if ($iamByName.ContainsKey($name)) {
        throw "Duplicate IAM group name: '$name'."
    }

    if (-not $iamIds.Add($id)) {
        throw "Duplicate IAM group object ID: '$id'."
    }

    $iamByName.Add($name, $group)
}

$result = [pscustomobject][ordered]@{
    DefaultValues = [pscustomobject][ordered]@{
        IT_ServiceGruppe                 = 'SCM000000070680'
        Funktionsbeschreibung            = 'Bereitsteller'
        Zeitraum_der_Rechtevergabe        = 'permanent'
        Benutzerkreis                    = 'Atruvia'
        SODKlasse                        = 'SOD Klasse: SoD neutral (0)'
        bestellbar                       = '1'
        SOD_Empfehlung_ignorieren         = '0'
        Begruendung_der_SOD_Abweichung    = ''
        Einschraenkungen                 = ''
        Rollentreuhaender_Vorabfreigabe   = '0'
    }
    TechnischeFunktionsRollen = @()
}

$roles = [Collections.Generic.List[object]]::new()
$rolesByKey = [Collections.Generic.Dictionary[string, object]]::new(
    [StringComparer]::Ordinal
)

if (-not [string]::IsNullOrWhiteSpace($CurrentIamTfr)) {
    $result = Read-JsonFile -Path $CurrentIamTfr

    if ($null -eq $result.PSObject.Properties['DefaultValues'] -or
        $null -eq $result.PSObject.Properties['TechnischeFunktionsRollen'] -or
        $null -eq $result.TechnischeFunktionsRollen) {
        throw 'CurrentIamTfr must contain DefaultValues and TechnischeFunktionsRollen.'
    }

    foreach ($role in @($result.TechnischeFunktionsRollen)) {
        $key = Get-RequiredString $role 'Serviceinterne_Rolle' 'Existing role'

        ConvertTo-RoleMembers -Role $role -IamByName $iamByName

        if ($rolesByKey.ContainsKey($key)) {
            throw "Duplicate Serviceinterne_Rolle in CurrentIamTfr: '$key'."
        }

        $rolesByKey.Add($key, $role)
        $roles.Add($role)
    }
}

$gdapNames = [Collections.Generic.HashSet[string]]::new(
    [StringComparer]::Ordinal
)
$gdapIds = [Collections.Generic.HashSet[string]]::new(
    [StringComparer]::Ordinal
)
$newRoleKeys = [Collections.Generic.HashSet[string]]::new(
    [StringComparer]::Ordinal
)

foreach ($group in @($gdapGroups)) {
    $name = Get-RequiredString $group 'roleAssignableSecurityGroupName' 'GDAP group'
    $id = Get-RequiredString $group 'roleAssignableSecurityGroupObjectId' "GDAP group '$name'"
    $roleName = Get-RequiredString $group 'roleName' "GDAP group '$name'"

    if (-not $gdapNames.Add($name)) {
        throw "Duplicate GDAP group name: '$name'."
    }

    if (-not $gdapIds.Add($id)) {
        throw "Duplicate GDAP group object ID: '$id'."
    }

    if (-not $iamByName.ContainsKey($name)) {
        throw "No exactly matching IAM group name found for '$name'."
    }

    $iamGroup = $iamByName[$name]

    if (-not [string]::Equals(
        $id,
        $iamGroup.roleAssignableSecurityGroupObjectId,
        [StringComparison]::Ordinal
    )) {
        throw "Object ID mismatch between GDAP and IAM inputs for '$name'."
    }

    $key = $roleName -replace '\s+', ''
    $komponente = Get-Komponente -GroupName $name

    if (-not $newRoleKeys.Add($key)) {
        throw "Multiple GDAP groups produce the same Serviceinterne_Rolle: '$key'."
    }

   if ($rolesByKey.ContainsKey($key)) {
        $existing = $rolesByKey[$key]
        $matchingMemberFound = $false

        foreach ($member in $existing.members) {
            $identity = Get-MemberIdentity -Member $member -Context "Existing role '$key'"

            $sameName = [string]::Equals(
                $identity.displayName,
                $name,
                [StringComparison]::Ordinal
            )
            $sameId = [string]::Equals(
                $identity.objectId,
                $id,
                [StringComparison]::Ordinal
            )

            if ($sameName -and $sameId) {
                $matchingMemberFound = $true
            }
            elseif ($sameName -or $sameId) {
                throw "Existing role '$key' contains a member with a conflicting group name or object ID."
            }
        }

        if (-not $matchingMemberFound) {
            throw "Existing role '$key' does not contain the expected member '$name' with objectId '$id'."
        }

        # Preserve the existing entry and all additional validated members.
        continue
    }

    $descriptionProperty = $iamGroup.PSObject.Properties['Fachbeschreibung']
    $description = ''

    if ($null -ne $descriptionProperty -and
        $null -ne $descriptionProperty.Value) {
        if ($descriptionProperty.Value -isnot [string]) {
            throw "Fachbeschreibung must be a string for IAM group '$name'."
        }

        $description = $descriptionProperty.Value
    }

    $newRole = [pscustomobject][ordered]@{
        Komponente           = $komponente
        Serviceinterne_Rolle = $key
        Wirkende_Umgebung    = $Stage
        Fachbeschreibung    = $description
        members             = @(
            [pscustomobject][ordered]@{
                displayName = $name
                objectId    = $id
            }
        )
    }

    ConvertTo-RoleMembers -Role $newRole -IamByName $iamByName

    $roles.Add($newRole)
    $rolesByKey.Add($key, $newRole)
}

# Require both input files to describe the same set of groups.
foreach ($name in $iamByName.Keys) {
    if (-not $gdapNames.Contains($name)) {
        throw "IAM group '$name' has no corresponding GDAP group."
    }
}

$result.TechnischeFunktionsRollen = @(
    foreach ($role in $roles) {
        $nameParameters = @{
            Role     = $role
            Defaults = $result.DefaultValues
        }

        Add-CalculatedRoleName @nameParameters
    }
)

# Serialize before creating the directory or writing output.
$json = ConvertTo-Json -InputObject $result -Depth 100

# Serialize before creating the directory or writing output.
$json = ConvertTo-Json -InputObject $result -Depth 100

if (-not (Test-Path -LiteralPath $OutputPath -PathType Container)) {
    $directoryParameters = @{
        Path        = $OutputPath
        ItemType    = 'Directory'
        Force       = $true
        ErrorAction = 'Stop'
    }
    $null = New-Item @directoryParameters
}

$targetPath = Join-Path -Path $OutputPath -ChildPath $OutputFile
$targetPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath(
    $targetPath
)

# UTF-8 without BOM, consistent across Windows PowerShell and PowerShell 7.
[IO.File]::WriteAllText(
    $targetPath,
    $json,
    [Text.UTF8Encoding]::new($false)
)

Write-Output $targetPath