This folder contains the definition of Privileged Identity Management for the Governance Tenant itself.

## Role configuration

The configuration supports:

- Maximum activation duration.
- MFA, justification, and ticket information requirements.
- Default settings with role-specific overrides.

Only the merged rule objects are sent to Microsoft Graph. Configuration
metadata such as role names and role definition IDs is not included in
the PATCH request body.

### Example configuration
```json
{
  "scopeId": "/",
  "scopeType": "DirectoryRole",
  "defaults": {
    "activationRule": {
      "@odata.type": "#microsoft.graph.unifiedRoleManagementPolicyExpirationRule",
      "id": "Expiration_EndUser_Assignment",
      "isExpirationRequired": true,
      "maximumDuration": "PT4H",
      "target": {
        "caller": "EndUser",
        "operations": [
          "all"
        ],
        "level": "Assignment",
        "inheritableSettings": [],
        "enforcedSettings": []
      }
    },
    "enablementRule": {
      "@odata.type": "#microsoft.graph.unifiedRoleManagementPolicyEnablementRule",
      "id": "Enablement_EndUser_Assignment",
      "enabledRules": [
        "MultiFactorAuthentication",
        "Justification"
      ],
      "target": {
        "caller": "EndUser",
        "operations": [
          "all"
        ],
        "level": "Assignment",
        "inheritableSettings": [],
        "enforcedSettings": []
      }
    }
  },
  "roleOverrides": [
    {
      "roleDefinitionId": "62e90394-69f5-4237-9190-012177145e10",
      "roleDisplayName": "Global Administrator",
      "activationRule": {
        "maximumDuration": "PT1H"
      },
      "enablementRule": {
        "enabledRules": [
          "MultiFactorAuthentication",
          "Justification",
          "Ticketing"
        ]
      }
    }
  ]
}
```
### Top-level properties

| Property | Description |
|---|---|
| `scopeId` | Policy assignment scope. Use `/` for tenant-wide directory roles. Defaults to `/` when omitted. |
| `scopeType` | Policy assignment scope type. Use `DirectoryRole` for Entra ID roles. Defaults to `DirectoryRole` when omitted. |
| `defaults` | Default Graph policy rules applied to every discovered role policy assignment in the configured scope. |
| `roleOverrides` | Array of role-specific overrides. Use `[]` when no overrides are needed. |

The default applies to discovered PIM policy assignments, not only the
roles listed in `roleOverrides`. The script updates existing policies;
it does not create role assignments or enable roles for PIM.

### Default rules

#### Activation duration: `defaults.activationRule`

Controls the maximum duration of an eligible user's role activation.

| Property | Expected value |
|---|---|
| `@odata.type` | `#microsoft.graph.unifiedRoleManagementPolicyExpirationRule` |
| `id` | `Expiration_EndUser_Assignment` |
| `isExpirationRequired` | `true` |
| `maximumDuration` | ISO 8601 duration, such as `PT1H`, `PT4H`, or `PT8H`. |
| `target.caller` | `EndUser` |
| `target.operations` | `["all"]` |
| `target.level` | `Assignment` |
| `target.inheritableSettings` | `[]` |
| `target.enforcedSettings` | `[]` |

Entra ID PIM role activation settings support a maximum duration between
1 and 24 hours. Graph performs the final validation of submitted settings.

Keep the rule identity and target fields as shown above. Normally, only
`maximumDuration` needs to differ between roles.

This rule does not configure the expiration of eligible assignments or
permanent active assignments.

#### Activation requirements: `defaults.enablementRule`

Controls which requirements apply when a user activates an eligible role.

| Property | Expected value |
|---|---|
| `@odata.type` | `#microsoft.graph.unifiedRoleManagementPolicyEnablementRule` |
| `id` | `Enablement_EndUser_Assignment` |
| `enabledRules` | Array containing the requirements to enable. |
| `target.caller` | `EndUser` |
| `target.operations` | `["all"]` |
| `target.level` | `Assignment` |
| `target.inheritableSettings` | `[]` |
| `target.enforcedSettings` | `[]` |

Supported `enabledRules` values:

| Value | Effect |
|---|---|
| `MultiFactorAuthentication` | Requires MFA for activation. |
| `Justification` | Requires a justification for activation. |
| `Ticketing` | Requires ticket information for activation. It does not validate the ticket against an external ticketing system. |

Omit `defaults.enablementRule` to leave existing activation requirements
unchanged. Set `enabledRules` to `[]` to disable all requirements
controlled by this rule.

Requiring MFA does not guarantee a fresh MFA prompt for every activation.
An existing session's MFA claim may satisfy the requirement. Conditional
Access authentication context and authentication strength are separate
settings and are not managed by this configuration.

### Role overrides

Each override identifies a role and supplies only the properties that
should differ from the defaults.

| Property | Description |
|---|---|
| `roleDefinitionId` | Required role definition ID used to match the role's policy assignment. |
| `roleDisplayName` | Optional informational name used in logs and Git reviews. It is not used for matching. |
| `activationRule` | Optional partial override of the default activation-duration rule. |
| `enablementRule` | Optional partial override of the default activation-requirements rule. |

Role definition IDs must be unique within `roleOverrides`. For built-in
roles, use the built-in role definition ID rather than a tenant-specific
policy ID. Policy IDs are resolved by the script at runtime.

An override requires a corresponding default rule. For example,
`roleOverrides[].enablementRule` requires `defaults.enablementRule`.

### Merge behavior

The script merges each override into its corresponding default:

- Object properties are merged recursively.
- Scalar values replace their default values.
- Arrays replace the complete default array; they are not appended.
- Properties omitted from an override retain their default values.
- Do not use `null` to mean "unchanged"; omit the property instead.

For example, adding ticketing while retaining MFA and justification
requires all three values in the override:

    {
      "enabledRules": [
        "MultiFactorAuthentication",
        "Justification",
        "Ticketing"
      ]
    }

An override containing only `["Ticketing"]` would remove the default MFA
and justification requirements for that role.

### Effective settings in the example

| Role | Maximum activation duration | Activation requirements |
|---|---|---|
| Global Administrator | 1 hour | MFA, justification, and ticket information |
| Every other discovered role | 4 hours | MFA and justification |

### Applying a configuration

Preview the changes using parameter splatting:

    $parameters = @{
        Tenant            = 'contoso.onmicrosoft.com'
        ConfigurationPath = '.\config\contoso.json'
        WhatIf            = $true
    }

    .\Set-PimRoleManagementPolicies.ps1 @parameters

Remove `WhatIf` or set it to `$false` to apply the configuration.

Each policy rule is updated through a separate Microsoft Graph PATCH
request. Updates are not transactional: if a request fails, earlier
successful updates remain applied.

Approval requirements, notifications, authentication context, and
assignment expiration are not managed by this configuration.


## Microsoft Entra PIM role groups

`New-EntraPimRoleGroups.ps1` creates role-assignable security groups in Microsoft Entra ID and assigns Entra directory roles to them.

The configuration determines whether each group receives an **eligible** or **active** assignment.

### Requirements

- PowerShell 7 or later
- The `Microsoft.Graph.Authentication` module
- A Microsoft Entra ID tenant with licensing for Privileged Identity Management
- An account authorized to:
  - Create role-assignable security groups
  - Read Entra role definitions
  - Create active and eligible role assignments

Install the required module if it is not already available:

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
```

The script connects to Microsoft Graph interactively and requests these delegated scopes:

- `Group.ReadWrite.All`
- `RoleManagement.ReadWrite.Directory`

Administrative consent may be required for these permissions.

### JSON configuration

The input file must contain a JSON array. Each object describes one security group and its Entra role assignment.

```json
[
  {
    "roleName": "Global Administrator",
    "roleTemplateId": "62e90394-69f5-4237-9190-012177145e10",
    "securityGroupName": "GOV-PIE-GlobalAdministrator",
    "assignmentType": "Eligible"
  },
  {
    "roleName": "Global Reader",
    "roleTemplateId": "f2ef992c-3afb-46b9-b7cf-a126ee74c451",
    "securityGroupName": "GOV-PIM-GlobalReader",
    "assignmentType": "Active"
  }
]
```

#### Schema

| Property | Type | Required | Description |
|---|---|---:|---|
| `roleName` | String | Yes | Human-readable Entra role name. The script compares it with the role definition returned by Microsoft Graph and displays a warning if the names do not match. |
| `roleTemplateId` | GUID string | Yes | Template ID of the built-in Entra directory role. The script validates the ID against the Microsoft Graph role-management API and uses it as the PIM `roleDefinitionId`. |
| `securityGroupName` | String | Yes | Display name of the role-assignable security group. It must be unique within the JSON file. |
| `assignmentType` | String | Yes | Assignment type. Supported values are `Eligible` and `Active`. Values are case-sensitive. |

#### Assignment types

##### `Eligible`

Creates an eligible PIM assignment through:

```text
POST /v1.0/roleManagement/directory/roleEligibilityScheduleRequests
```

Members of the group are eligible for the role and must activate it according to the tenant's PIM policies.

Creating this assignment does **not** activate the role for any group member.

##### `Active`

Creates a standing active assignment through:

```text
POST /v1.0/roleManagement/directory/roleAssignmentScheduleRequests
```

Members of the group receive the role without performing a PIM activation.

In this configuration, `Active` describes the assignment type. It does not instruct the script to activate a pre-existing eligible assignment.

### JSON requirements

The configuration must satisfy the following rules:

1. The root value must be a non-empty JSON array.
2. Every entry must contain all four properties.
3. `roleTemplateId` must be a valid GUID.
4. `assignmentType` must be either `Eligible` or `Active`.
5. Every `securityGroupName` must be unique in the JSON file.
6. Existing groups with the configured names must be:
   - Security enabled
   - Role assignable
7. Group display names should be unique in the tenant. The script stops if multiple groups with the same configured name are found.

### Complete example

Create a file such as `roles.json`:

```json
[
  {
    "roleName": "Global Administrator",
    "roleTemplateId": "62e90394-69f5-4237-9190-012177145e10",
    "securityGroupName": "GOV-PIE-GlobalAdministrator",
    "assignmentType": "Eligible"
  },
  {
    "roleName": "Global Reader",
    "roleTemplateId": "f2ef992c-3afb-46b9-b7cf-a126ee74c451",
    "securityGroupName": "GOV-PIM-GlobalReader",
    "assignmentType": "Active"
  },
  {
    "roleName": "AI Administrator",
    "roleTemplateId": "d2562ede-74db-457e-a7b6-544e236ebb61",
    "securityGroupName": "GOV-PIE-AIAdministrator",
    "assignmentType": "Eligible"
  },
  {
    "roleName": "Security Administrator",
    "roleTemplateId": "194ae4cb-b126-40b2-bd5b-6091b380977d",
    "securityGroupName": "GOV-PIE-SecurityAdministrator",
    "assignmentType": "Eligible"
  },
  {
    "roleName": "Security Reader",
    "roleTemplateId": "5d6b6bb7-de71-4623-b4af-96380a352509",
    "securityGroupName": "GOV-PIM-SecurityReader",
    "assignmentType": "Active"
  }
]
```

### Running the script

The script accepts two mandatory parameters:

| Parameter | Description |
|---|---|
| `-JsonPath` | Path to the JSON configuration file. Relative and absolute paths are supported. |
| `-TenantFqdn` | Fully qualified domain name of the target tenant, such as `contoso.onmicrosoft.com`. |

Run the script from PowerShell 7:

```powershell
.\pim\New-EntraPimRoleGroups.ps1 -JsonPath '.\pim\roles.json' -TenantFqdn 'contoso.onmicrosoft.com'
```

To display verbose Microsoft Graph request information:

```powershell
.\pim\New-EntraPimRoleGroups.ps1 -JsonPath '.\pim\roles.json' -TenantFqdn 'contoso.onmicrosoft.com' -Verbose
```

The script calls `Connect-MgGraph`, and interactive authentication may therefore be required.

### Script behavior

For every JSON entry, the script:

1. Retrieves and validates the Entra role definition.
2. Searches for a group with the configured display name.
3. Reuses the group when it is already a role-assignable security group.
4. Creates the group when it does not exist.
5. Checks whether the requested role assignment already exists.
6. Creates an eligible or active assignment as configured.

The script does not call `POST /directoryRoles` and does not activate a directory role or a user's eligible PIM assignment.

### Idempotency

The script is designed to be rerun safely:

- Existing role-assignable groups are reused.
- Existing assignments of the requested type are skipped.
- A group that exists but is not role assignable causes the script to stop.
- Multiple groups with the same configured display name cause the script to stop.

An eligible assignment and an active assignment are different assignment types. The existence of one does not cause the other to be skipped.

### Propagation delays

Microsoft Entra ID and the PIM role-management service are eventually consistent. Immediately after a group is created, PIM may temporarily return:

```text
SubjectNotFound: The subject is not found.
```

The script retries only the failed PIM assignment request when this response occurs. Other Graph errors are not retried automatically.

By default, the assignment request is attempted up to 30 times with a 10-second delay between attempts.

### Troubleshooting

#### `SubjectNotFound`

The new group has not yet propagated to the PIM service. The script should retry the assignment automatically.

If the error remains after all retries:

- Confirm that the group exists.
- Confirm that `isAssignableToRole` is `true`.
- Confirm that the signed-in account has the required permissions and Entra role.
- Rerun the script after allowing additional time for replication.

#### Existing group is not role assignable

The `isAssignableToRole` property can only be set when a group is created. An existing standard group cannot be converted into a role-assignable group.

Delete or rename the conflicting group, or choose another `securityGroupName`.

#### Role name mismatch warning

The supplied `roleTemplateId` exists, but its Graph display name differs from `roleName`.

Correct either `roleName` or `roleTemplateId` in the JSON. The template ID determines which role is actually assigned.

#### Insufficient privileges

Verify that:

- Microsoft Graph permissions have received consent.
- The signed-in administrator can create role-assignable groups.
- The signed-in administrator can manage Entra role assignments.
- PIM and the requested role-assignment features are available in the tenant.

### Security considerations

Role-assignable groups can grant highly privileged access.

- Prefer `Eligible` assignments for privileged administrative roles.
- Use `Active` assignments only when standing access is explicitly required.
- Restrict who can modify group membership and ownership.
- Review group memberships and PIM assignments regularly.
- Protect privileged accounts with strong authentication controls.