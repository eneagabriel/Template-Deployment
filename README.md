# Governance Tenant Configuration

General idea for structure:

- (for now) file-based configuration tracking. This will be a database later on, the current JSON is already the rough draft of a possible DB scheme. 
- Admins receive a documented script based workflow to
    - Manage Atruvia PIM configuration and role-assignments for Governance Tenant
    - Manage Atruvia GDAP IAM for Governed Tenants
        - Define Roles in a configuration
        - Generate necessary role-assignable security groups
        - Generate classification from EntraOps project (EAM Model)
        - Deploy role-assignable Security Groups for GDAP Privileges, deployment tracked in JSON
        - Generate new Governance Templates
        - Apply Governance Templates to all tenants of a tenant group 
    - Generate definitions for Atruvia IAM (OneIM / ZIAM)
        - Security Groups
        - Technische Funktionsrollen (TFR)
        - Mapping of Security Groups into TFR
        - Generation of CSVs to perform mass import into ZIAM
- The flow generates a file that documents the current configuration
- Current Configuration output of one step serves as input for the following steps
- In code IAM Objects are identified by their ID, not by name

## 01 PIM Rollenkonfiguration 

Siehe auch: [PIM README.md](.\pim\README.md)

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
.\pim\Set-PimRoleManagementPolicies.ps1 -Tenant $tenantFqdn -ConfigurationPath .\pim\$($tenantFqdn)\roleManagementPolicy.json
```

## 02 PIM Role Assignment

### 02.01 Add new PIM Role Assignment

Add the following entry to `.pim\\<Tenant>\pimRoleAssignments.json`

```json
{
    "roleName": "Global Administrator",
    "roleTemplateId": "62e90394-69f5-4237-9190-012177145e10",
    "securityGroupName": "GOV-PIE-GlobalAdministrator",
    "assignmentType": "Eligible"
}
```

## 02.02 Create PIM Groups for Governance Tenant and assign roles

Create the role-assignable groups ourselves (OneIM can't create those yet) and assign the directory roles:

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"

$params = @{
    TenantFqdn = $tenantFqdn
    Jsonpath = ".\pim\$($tenantFqdn)\pimRoleAssignments.json"
    OutputPath = ".\pim\$($tenantFqdn)\current\$($tenantFqdn)_pimRoleAssignments.json"
}

.\pim\New-EntraPimRoleGroups.ps1 @params
```

This will update `.\pim\<TENANT>\current\<tenant>_PimRoleAssignments.json


- TODO: Add EntraOps Classification to role definition as in GDAP Security Groups
- TODO: `securityGroupName` and `roleAssignableSecurityGroupName` are duplicates, `securityGroupName` can be removed
- TODO: Ensure objectIds are verified against the current deployment under `.\current\`

## 03 GDAP Security Groups

GDAP Security Groups are deployed in multiple steps.

### 03.01 Add a new GDAP Role

Edit the json in for the tenant group in `.\gdap\<tenant>\<tenantgroup>_gdap_pimRoleAssignments.json`. You only need to change the values in the example, everything else will be updated automatically.

```json
{
    "roleName": "Security Administrator",
    "roleTemplateId": "194ae4cb-b126-40b2-bd5b-6091b380977d",
    "roleAssignableSecurityGroupName": "GDAP-Bnk-PIM-SecurityAdministrator",
    "activeAssignmentSecurityGroupName": "",
    "eligibleAssignmentSecurityGroupName": "",
    "eamTierLevelName": "",
    "eamTierLevelTagValue": "",
    "entraOpsCategories": [
    ],
    "primaryGovernanceCategory": "",
    "restrictedAdminUnitDisplayName": ""
}
```

Update the Metadata of the security groups:

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
.\gdap\Get-GdapRoleTierClassification.ps1 -json .\gdap\$($tenantFqdn)\Bnk_gdap_pimRoleAssignments.json -OutputFile .\gdap\$($tenantFqdn)\Bnk_gdap_pimRoleAssignments.json
```

- TODO: Add license requirements for roles. Those need to be OneIM Security Groups as well. 

### 03.02 Deploy GDAP role-assignable Security Groups

Input for the deployment is the created JSON in `.\gdap\<tenant>\<tenantgroup>_gdap_pimRoleAssignments.json`

The script will:

1. Check if role-assignable security group exists, if not create it
2. Update the given outputfile with objectIds

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
.\gdap\Deploy-GdapPimGroups.ps1 -TenantFqdn $tenantFqdn -GdapPimRoleConfiguration ".\gdap\$($tenantFqdn)\Bnk_gdap_pimRoleAssignments.json" -OutputPath ".\gdap\$($tenantFqdn)\current\CurrentDeployment_Bnk_gdap_pimRoleAssignments.json"
```

Once done, the current deployment will be stored in the file given in `-OutputPath`. This file will be tracked in GIT, so there is no need to add timestamps, all changes will be tracked via git. 

### 03.03 OneIM

To bridge the world between the Atruvia internal Identity and Access Management (OneIM aka Zentrales Identity und Access Management - ZIAM aka OneIM), Security Groups need to be created in OneIM. Those security groups will be assigned to 'functional roles' (Technische Funktionsrolle, TFR), which can be ordered by Atruvia employees.

The following steps create the necessary data for a mass-import of groups and roles into OneIM by CRSISPIAM

#### 03.03.01 OneIM Security Groups

OneIM Security Groups will be generated from the current deployment JSON files. If new groups are detected some values need to be filled manually (especially `Technische Beschreibung`, `Fachbeschreibung` and `Technische Funktionsrollen`.)

```json
{
    {
        "roleAssignableSecurityGroupName": "",
        "roleAssignableSecurityGroupObjectId": "",
        "roleAssignableSecurityGroupSourceTenant":"",
        "Technische Beschreibung": "Mitglieder dieser Gruppe erhalten eine Lizenz 'Azure AD Premium P2'",
        "Art des Zugriffs": "lesender Zugriff",
        "Fachbeschreibung": "Mitglieder dieser Gruppe erhalten eine Lizenz 'Azure AD Premium P2'",
        "IT-Service": "Azure AD Banken",
        "Technische Funktionsrollen": [

        ]
    } 
}
```

**GDAP Security Groups**

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$tenantGroup = "Bnk" # Atr | Rss
$parameters = @{
    Stage = "Entwicklung"
    GovernanceTenantFqdn = "$tenantFqdn"
    GdapGroupDefinition  = ".\gdap\$($tenantFqdn)\current\CurrentDeployment_$($tenantGroup)_gdap_pimRoleAssignments.json"
    OutputPath           = ".\iam\$($tenantFqdn)\securityGroups"
    CurrentIamGroups     = ".\iam\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_Gdap_$($tenantGroup)_SecurityGroups.json"
    OutputFile         = "$($tenantFqdn)_IAM_Gdap_$($tenantGroup)_SecurityGroups.json"
}

.\iam\New-GdapIamSecurityGroups.ps1 @parameters
```

**Governance Tenant Privileged Identity Management Groups**

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$parameters = @{
    Stage = "Entwicklung"
    GovernanceTenantFqdn = "$tenantFqdn"
    GdapGroupDefinition  = ".\pim\$($tenantFqdn)\current\$($tenantFqdn)_PimRoleAssignments.json"
    OutputPath           = ".\iam\$($tenantFqdn)\securityGroups"
    CurrentIamGroups     = ".\iam\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_GOV_SecurityGroups.json"
    OutputFile         = "$($tenantFqdn)_IAM_GOV_SecurityGroups.json"
}

.\iam\New-GdapIamSecurityGroups.ps1 @parameters
```


#### 03.03.02 OneIM Functional Roles

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$tenantGroup = "Bnk" # Atr | Rss
$parameters = @{
    GovernanceTenantFqdn       = $tenantFqdn
    Stage                      = 'Entwicklung'
    GdapGroupDefinition        = ".\gdap\$($tenantFqdn)\current\CurrentDeployment_$($tenantGroup)_gdap_pimRoleAssignments.json"
    IamSecurityGroupDefinition = ".\iam\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_Gdap_$($tenantGroup)_SecurityGroups.json"
    # Ommit if it's the first time you create functional roles
    CurrentIamTfr              = ".\iam\$($tenantFqdn)\$($tenantFqdn)_IAM_TFR_GDAP_$($tenantGroup)_Entwicklung.json"
    OutputPath                 = ".\iam\$($tenantFqdn)"
}

.\iam\New-IamTechnischeFunktionsrollen.ps1 @parameters
```

The script will create a functional role for every security group and put it in a JSON. The security group that triggered the creation of the functional role will be added automatically as a member:

```json
{
  "DefaultValues": {
    "IT_ServiceGruppe": "SCM000000070680",
    "Funktionsbeschreibung": "Bereitsteller",
    "Zeitraum_der_Rechtevergabe": "permanent",
    "Benutzerkreis": "Atruvia",
    "SODKlasse": "SOD Klasse: SoD neutral (0)",
    "bestellbar": "1",
    "SOD_Empfehlung_ignorieren": "0",
    "Begruendung_der_SOD_Abweichung": "",
    "Einschraenkungen": "",
    "Rollentreuhaender_Vorabfreigabe": "0"
  },
  "TechnischeFunktionsRollen": [
    {
      "Name": "AzureAD_GDAP-Banken_Bereitsteller_PowerPlatformAdministrator_permanent_Entwicklung",
      "Komponente": "GDAP-Banken",
      "Serviceinterne_Rolle": "PowerPlatformAdministrator",
      "Wirkende_Umgebung": "Entwicklung",
      "Fachbeschreibung": "Schreibende Berechtigungen auf alle Aspekte von Microsoft Power Platform in der Tenantgruppe Banken",
      "members": [
        {
          "displayName": "GDAP-Bnk-PIM-PowerPlatformAdministrator",
          "objectId": "063ccd13-8b41-4d27-aed0-f68b0c53fadb"
        }
      ]
    }
  ]
}
```

#### 03.03.03 Create CSV Imports for OneIM

OneIM only accepts defined CSV inputs for mass-imports. Templates are stored in `.\iamTemplates`.

** GDAP Security Groups**

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$tenantGroup = "Bnk" # Atr | Rss

$params = @{
    TemplateCsvPath = ".\iam\iamTemplates\OneIM_ImportTemplate_Anlegen_EntraID_Rechtegruppe.csv"
    InputJsonPath = ".\iam\\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_Gdap_$($tenantGroup)_SecurityGroups.json"
    OutputCsvPath = ".\ZIAM_Import_GDAP-$($tenantGroup).csv"
}

.\iam\New-IamSecurityGroupCsvFromTemplate.ps1 @params
```

##### Governance Tenant PIM Security Groups

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"

$params = @{
    TemplateCsvPath = ".\iam\iamTemplates\OneIM_ImportTemplate_Anlegen_EntraID_Rechtegruppe.csv"
    InputJsonPath = ".\iam\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_GOV_SecurityGroups.json"
    OutputCsvPath = ".\ZIAM_Import_GOV.csv"
}

.\iam\New-IamSecurityGroupCsvFromTemplate.ps1 @params
```

##### Governance Tenant Lizenz Security Groups

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"

$params = @{
    TemplateCsvPath = ".\iam\iamTemplates\OneIM_ImportTemplate_Anlegen_EntraID_Rechtegruppe.csv"
    InputJsonPath = ".\iam\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_LIC_SecurityGroups.json"
    OutputCsvPath = ".\ZIAM_Import_LIC.csv"
}

.\iam\New-IamSecurityGroupCsvFromTemplate.ps1 @params
```

##### OneIM Functional Roles (TFR)

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"

$params = @{
    TemplateCsvPath = ".\iam\iamTemplates\OneIM_ImportTemplate_Anlage_TFR_2026.csv"
    InputJsonPath = ".\iam\$($tenantFqdn)\$($tenantFqdn)_IAM_TFR_GDAP_BNK_Entwicklung.json"
    OutputCsvPath = ".\ZIAM_Import_TFR.csv"
    Delimiter = ";"
    Verbose = $true
}

.\iam\New-IamTechnischeFunktionsrollenCsvFromTemplate.ps1 @params

```

## 04 Create Governance Templates



## 05 Automated Governance Handshake

### Initial Handshake

The initial handshake has three steps: the Member (governed tenant) sends a governance invitation to the Master (governing tenant), the Master answers with a governance request that carries a template, and the Member accepts it. `Template-Deployment-Atruvia\governanceRelationships\Invoke-GovernanceHandshake.ps1` automates them in one script, one terminal and one engine: it signs in to the Master and then to each Member in the browser, uses or activates the PIM role `Tenant Governance Administrator` (fallback: `Global Administrator`; the activation sends no duration unless `-RoleActivationDurationMinutes` is given, so the tenant's role settings decide, and the script never reads the PIM policy; an activated role with less than 15 minutes left is deactivated and activated again only with `-RenewExpiringRole`), lets the Member send the invitation (or reuses a valid one) and confirms it in the Master (phase 1). With `-ConfigurationPath` it then runs phase 2 in the same Member session: it reads the managed templates of the Member's tenant group from the Master (never from the `governanceTemplates` folder), compares them with the Member's active relationships and open requests (Missing, Stale, Current, PendingRequest), creates one request per missing or stale template in the Master (Graph v1.0, with a single fallback to beta), accepts it in the Member (a confirmation prompt per request; `-Confirm:$false` skips it) and verifies in the Master that the relationship is active with the expected version. Orphan and empty relationships are reported as warnings and are terminated only after an explicit yes per relationship, at the end of the run (this needs the role `Tenant Governance Relationship Administrator`, fallback `Global Administrator`; `Tenant Governance Administrator` is not enough). Phase 2 is implemented and tested offline only, not live yet. Start the script in `pwsh` (PowerShell 7.6), not in `powershell.exe`, and put the built `AzureApiEngine` module (provided by Lennart, not part of this repository) next to the script.

```powershell
$params = @{
    GoverningTenantFqdn = "bankenit00003681e06.onmicrosoft.com"
    ConfigurationPath   = ".\Template-Deployment-Atruvia\governanceRelationships\bankenit00003681e06.onmicrosoft.com\governanceRelationships.json"
}

# Preview: sign-ins and read-only calls only; the log names the requests that would be sent
.\Template-Deployment-Atruvia\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params -WhatIf

# Run (asks before every acceptance; add -Confirm:$false to skip the prompt), then show the failed Members (if any)
$results = .\Template-Deployment-Atruvia\governanceRelationships\Invoke-GovernanceHandshake.ps1 @params
$results | Where-Object Status -eq 'Failed' | Format-List Member, Message
```

Siehe auch: [Governance Relationships README.md](.\Template-Deployment-Atruvia\governanceRelationships\README.md) (Anleitung mit Befehlen, Fällen, Ergebnissen und Meldungen)

### Handshake after update of Governance Templates