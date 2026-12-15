Param(
    [Parameter(Mandatory)]
    $json,
    $OutputFile
)

function Get-PrimaryGovernanceCategory {
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ValueFromPipeline)]
        [AllowEmptyCollection()]
        [object[]] $Categories
    )

    begin {
        $categoryPriority = @(
            'global'
            'readOnly'
            'identity'
            'securityAndCompliance'
            'devices'
            'collaboration'
            'other'
        )
    }

    process {
        # Supports:
        #   @('identity', 'securityAndCompliance')
        #   'identity, securityAndCompliance'
        #   '{identity, securityAndCompliance}'
        $normalizedCategories = @(
            $Categories |
                ForEach-Object {
                    if ($_ -is [string]) {
                        $_.Trim().Trim('{', '}') -split '\s*,\s*'
                    }
                    else {
                        [string] $_
                    }
                } |
                ForEach-Object { $_.Trim() } |
                Where-Object { $_ } |
                Select-Object -Unique
        )

        if ($normalizedCategories.Count -eq 0) {
            throw 'At least one category must be provided.'
        }

        $primaryCategory = $categoryPriority |
            Where-Object { $normalizedCategories -contains $_ } |
            Select-Object -First 1

        if (-not $primaryCategory) {
            throw "No supported category found in: $($normalizedCategories -join ', ')"
        }

        $primaryCategory
    }
}


$entraops = Iwr https://raw.githubusercontent.com/Cloud-Architekt/AzurePrivilegedIAM/refs/heads/main/Classification/Classification_EntraIdDirectoryRoles.json | ConvertFrom-JSON

$current = Get-Content $json -Raw | ConvertFrom-JSON

$result = New-Object System.Collections.Generic.List[psobject]

foreach( $role in $current ){

    $classification = $entraOps | Where-Object{ $_.roleId -eq $role.roleTemplateId }

    $securityGroupName = if ($role.securityGroupName) {
        [string] $role.securityGroupName
    } elseif ($role.roleAssignableSecurityGroupName) {
        [string] $role.roleAssignableSecurityGroupName
    } else {
        throw "Role '$($role.roleName)' ($($role.roleTemplateId)) is missing 'securityGroupName' / 'roleAssignableSecurityGroupName' in $json."
    }

    $tenantToken = ($securityGroupName.Split("-"))[1]
    if (-not $tenantToken) {
        throw "Could not derive tenant token from securityGroupName '$securityGroupName' for role '$($role.roleName)'. Expected format 'GDAP-<Tenant>-...'."
    }

    $obj = New-Object psobject -Property @{
        roleName = $role.roleName
        roleTemplateId = $role.roleTemplateId
        roleAssignableSecurityGroupName = $securityGroupName
        # Wurden verworfen, da ZIAM nur Mitgliedschaft direkt verwaltet. Role-assignable unterstützt kein group-nesting
        activeAssignmentSecurityGroupName = "GDAP-$tenantToken-IAM-" + ($role.RoleName.Replace(' ','')) + "-Active"
        restrictedAdminUnitDisplayName = "T0-GDAP-IAM-SecurityGroups"
        eligibleAssignmentSecurityGroupName = "GDAP-$tenantToken-IAM-" + ($role.RoleName.Replace(' ','')) + "-Eligble"
        eamTierLevelTagValue = $classification.Classification.EamTierLevelTagValue
        eamTierLevelName = $classification.Classification.EAMTierLevelName
        entraOpsCategories = $classification.Categories -Split ","
        primaryGovernanceCategory = (Get-PrimaryGovernanceCategory -Categories ($classification.Categories -Split ",") )

    }

    $result.Add($obj)

}

$projected = $result | Select-Object roleName, roleTemplateId, roleAssignableSecurityGroupName,activeAssignmentSecurityGroupName,eligibleAssignmentSecurityGroupName, eamTierLevelName, eamTierLevelTagValue, entraOpsCategories, primaryGovernanceCategory, restrictedAdminUnitDisplayName

if ($OutputFile) {
    # Write atomically via a temp file so that read-then-overwrite of the same path cannot corrupt input on failure.
    $outDir = Split-Path -Parent ([System.IO.Path]::GetFullPath($OutputFile))
    if ($outDir -and -not (Test-Path $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
    $tempOutput = [System.IO.Path]::Combine($outDir, [System.IO.Path]::GetRandomFileName())
    try {
        $projected | ConvertTo-Json -Depth 10 | Set-Content -Path $tempOutput -Encoding utf8
        Move-Item -Path $tempOutput -Destination $OutputFile -Force
    }
    finally {
        if (Test-Path $tempOutput) { Remove-Item $tempOutput -Force -ErrorAction SilentlyContinue }
    }
}

return $result