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