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

$current = Get-Content $json | ConvertFrom-JSON

$result = New-Object System.Collections.Generic.List[psobject]

foreach( $role in $current ){

    $classification = $entraOps | Where-Object{ $_.roleId -eq $role.roleTemplateId }

    $obj = New-Object psobject -Property @{
        roleName = $role.roleName
        roleTemplateId = $role.roleTemplateId
        roleAssignableSecurityGroupName = $role.roleAssignableSecurityGroupName
        # Wurden verworfen, da ZIAM nur Mitgliedschaft direkt verwaltet. Role-assignable unterstützt kein group-nesting
        activeAssignmentSecurityGroupName = "GDAP-$(($role.roleAssignableSecurityGroupName.Split("-"))[1])-IAM-" + ($role.RoleName.Replace(' ','')) + "-Active"
        restrictedAdminUnitDisplayName = "T0-GDAP-IAM-SecurityGroups"
        eligibleAssignmentSecurityGroupName = "GDAP-$(($role.roleAssignableSecurityGroupName.Split("-"))[1])-IAM-" + ($role.RoleName.Replace(' ','')) + "-Eligble"
        eamTierLevelTagValue = $classification.Classification.EamTierLevelTagValue
        eamTierLevelName = $classification.Classification.EAMTierLevelName
        entraOpsCategories = $classification.Categories -Split ","
        primaryGovernanceCategory = (Get-PrimaryGovernanceCategory -Categories ($classification.Categories -Split ",") )

    }

    $result.Add($obj)

}

$result | Select-Object roleName, roleTemplateId, roleAssignableSecurityGroupName,activeAssignmentSecurityGroupName,eligibleAssignmentSecurityGroupName, eamTierLevelName, eamTierLevelTagValue, entraOpsCategories, primaryGovernanceCategory, restrictedAdminUnitDisplayName | ConvertTo-Json | Out-File $OutputFile

return $result