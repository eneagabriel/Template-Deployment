# Governance Tenant Configuration

## 01 PIM Rollenkonfiguration 

Siehe auch: [PIM README.md](.\pim\README.md)

```powershell
$tenantFqdn = "bankenit00008681e01.onmicrosoft.com"
.\pim\Set-PimRoleManagementPolicies.ps1 -Tenant $tenantFqdn -ConfigurationPath .\pim\$($tenantFqdn)\Gov_roleManagementPolicy.json
```

## 02 PIM Role Assignment

```powershell
$tenantFqdn = "bankenit00008681e01.onmicrosoft.com"
.\pim\SNew-EntraPimRoleGroups.ps1 -TenantFqdn $tenantFqdn -JsonPath .\pim\$($tenantFqdn)\Gov_pimRoleAssignments.json
```

### 02.01 Add new PIM Role Assignment

```json
{
    "roleName": "Global Administrator",
    "roleTemplateId": "62e90394-69f5-4237-9190-012177145e10",
    "securityGroupName": "GOV-PIE-GlobalAdministrator",
    "assignmentType": "Eligible"
}
```

## 03 GDAP Security Groups

GDAP Gruppen werden in mehreren Schritten deployed.

### 03.01 Hinzufügen von neuen GDAP Rollen

Folgendes JSON befüllen und Werte ändern. Leere Werte im Template werden automatisch gefüllt:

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

Füllen der fehlenden Werte ist automatisiert - neue GDAP Gruppen werden automatisch erkannt, bestehende Werte werden neu berechnet. Inputdatei wird mit aktualisierten Werten überschrieben.

```powershell
$tenantFqdn = "bankenit00008681e01.onmicrosoft.com"
.\Get-GdapRoleTierClassification.ps1 -json .\gdap\$($tenantFqdn)\Bnk_gdap_pimRoleAssignments.json -OutputFile .\gdap\$($tenantFqdn)\Bnk_gdap_pimRoleAssignments.json
```

### 03.02 Gruppen anlegen

Basis zur Anlage der Gruppen ist Output von `Get-GdapRoleTierClassification.ps1`.

1. Legt role-Assignable Security Groups und IAM-Security Groups an. 
2. Stellt sicher, dass IAM Security Group in RMAU sind die im JSON angegeben ist.

```powershell
$tenantFqdn = "bankenit00008681e01.onmicrosoft.com"
.\Deploy-GdapPimGroups.ps1 -TenantFqdn $tenantFqdn -GdapPimRoleConfiguration .\gdap\$($tenantFqdn)\Bnk_gdap_pimRoleAssignments.json -OutputPath .\gdap\$($tenantFqdn)\current\CurrentDeployment_Bnk_gdap_pimRoleAssignments.json
```

Mit Abschluss wird die Konfiguration inklusive objectIds unter 

### 04 Governance Template erstellen

### 05 Governance Handshake durchführen