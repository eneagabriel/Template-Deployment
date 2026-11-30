# IAM 

This folder contains scripts and configurations to onboard Entra ID PIM and GDAP to the Atruvia IAM.



## GDAP

Source ist the `CurrentDeployment_<TenantGroup>_gdap_pimRoleAssignments.json` Configuration of GDAP.

ZIAM API Dokumentation: https://bankenit.atlassian.net/wiki/spaces/ZIAMDOKU/pages/245389176/ZIAM+REST+API+Dokumentation#Bitmasken
Bitmask Explanation: https://bankenit.atlassian.net/wiki/spaces/ZIAMDOKU/pages/245389176/ZIAM+REST+API+Dokumentation#Bitmasken


### ZIAM Berechtigungsgruppen

#### GDAP Gruppen

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$parameters = @{
    Stage = "Entwicklung"
    GovernanceTenantFqdn = "$tenantFqdn"
    GdapGroupDefinition  = "..\gdap\$($tenantFqdn)\current\CurrentDeployment_Bnk_gdap_pimRoleAssignments.json"
    OutputPath           = ".\$($tenantFqdn)\securityGroups"
    CurrentIamGroups     = ".\$($tenantFqdn)\securityGroups\$($tenantFqdn).onmicrosoft.com_IAM_Gdap_SecurityGroups.json"
    # OutputFile         = 'IAM-SecurityGroups.json'
}

.\New-GdapIamSecurityGroups.ps1 @parameters
```

```json
{
    {
        "roleAssignableSecurityGroupName": "<currenConfig.role",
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

#### Lizenzgruppen

Werden aktuell vollständig manuell definiert

```json
{
    "Technische Funktionsrollen": [],
    "entraTenant": "bankenit00003681e06.onmicrosoft.com",
    "IT_Servicegruppe": "SCM000000070680",
    "Nutzender_IT_Service": "SCM000000070680",
    "Name": "GLO-LIC-AzureAD_EntraIdGovernance-Admin",
    "Namen_ueberschreiben": 0,
    "Fachbeschreibung": "Mitglieder dieser Gruppe erhalten eine Lizenz 'Entra ID Tenant Governance'",
    "Technische_Beschreibung": "Mitglieder dieser Gruppe erhalten eine Lizenz 'Entra ID Tenant Governance'",
    "Begruendung_der_Bestellung": "Neuanlage Rechtegruppe für Entra ID Governance Tenant",
    "Art_des_Zugriffs": 0,
    "Wirkende_Umgebungen": 1,
    "Dokumentationsort_atomare_Rechte": "CCK",
    "Hinweis_atomare_Rechte": "",
    "Kennzeichen": 0,
    "Begruendung_nicht_privilegiert": "Gruppe weist dem Benutzerobjekt ausschließlich eine Lizenz hinzu. Durch eine vorhandene Lizenz wird kein privilegierter Zugriff gewährt.",
    "ComplianceCheck_im_Aufbau": 1,
    "ComplianceCheck_Generate": "",
    "applicationID": ""
}
```

### ZIAM Technische Funktionsrollen

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$parameters = @{
    GovernanceTenantFqdn       = $tenantFqdn
    Stage                      = 'Entwicklung'
    GdapGroupDefinition        = "..\gdap\$($tenantFqdn)\current\CurrentDeployment_Bnk_gdap_pimRoleAssignments.json"
    IamSecurityGroupDefinition = ".\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_Gdap_SecurityGroups.json"
    #CurrentIamTfr              = ".\$($tenantFqdn)\$($tenantFqdn)_TechnischeFunktionsrollen_Entwicklung.json" # Optional
    OutputPath                 = ".\$($tenantFqdn)"
}

.\New-IamTechnischeFunktionsrollen.ps1 @parameters
```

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
        "Einschraenkungen": "", //empty string
        "Rollentreuhaender_Vorabfreigabe": "0",
    },
    "TechnischeFunktionsRollen": [
        {
            
            "Komponente": "", //TenantGroup: GDAP-Banken || GDAP-Atruvia || GDAP-Ressourcen
            "Serviceinterne_Rolle": "$GdapGroupDefinition.roleName", // Rolename without Spaces
            "Wirkende_Umgebung": "Stage", // Entwicklung || Integration || Produktion
            "Fachbeschreibung": "IamSecurityGroupDefinition.Fachbeschreibung", // technische Beschreibung der Rechtegruppe
            "roleAssignableSecurityGroupName" : "GdapGroupDefinition.roleAssignableSecurityGroupName",
            "roleAssignableSecurityGroupObjectId": "GdapGroupDefinition.roleAssignableSecurityGroupObjectId"
        }
    ]
}
```


## PIM

### Anlage Rechtegruppen 

Source is the currentDeployment configuration of PIM

```powershell
$tenantFqdn = "bankenit00003681e06.onmicrosoft.com"
$parameters = @{
    Stage = "Entwicklung"
    GovernanceTenantFqdn = "$tenantFqdn"
    GdapGroupDefinition  = "..\pim\$($tenantFqdn)\current\$($tenantFqdn)_PimRoleAssignments.json"
    OutputPath           = ".\$($tenantFqdn)\securityGroups"
    #CurrentIamGroups     = ".\$($tenantFqdn)\securityGroups\$($tenantFqdn)_IAM_GOV_SecurityGroups.json"
    OutputFile         = "$($tenantFqdn)_IAM_GOV_SecurityGroups.json"
}

.\New-GdapIamSecurityGroups.ps1 @parameters
```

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