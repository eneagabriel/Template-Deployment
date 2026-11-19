Yes. The Microsoft Graph permissions reference is the appropriate authoritative source for each Microsoft Graph permission’s identifier, description, permission type, and consent requirement. It does not assign the Atruvia tier. Atruvia must define that classification.

Complete structure
{
  "schemaVersion": 1,
  "defaultBehavior": "Reject",
  "resources": [
    {
      "resourceAppId": "00000003-0000-0000-c000-000000000000",
      "displayName": "Microsoft Graph",
      "permissions": [
        {
          "permissionName": "User.Read.All",
          "permissionType": "Role",
          "tier": 1
        },
        {
          "permissionName": "User.ReadWrite.All",
          "permissionType": "Role",
          "tier": 0
        },
        {
          "permissionName": "RoleManagement.ReadWrite.Directory",
          "permissionType": "Role",
          "tier": 0
        }
      ]
    }
  ]
}

Root properties
schemaVersion
"schemaVersion": 1


This is the version of our JSON schema, not:

the Microsoft Graph API version;
an application version;
a Governance Policy Template version;
a permission-catalog version from Microsoft.

It allows the script to recognize the structure it is processing.

Example:

if ($configuration.schemaVersion -ne 1) {
    throw "Nicht unterstützte Schemaversion: $($configuration.schemaVersion)"
}


If the structure changes later, for example by adding classification metadata or supporting several tier models, we can introduce:

"schemaVersion": 2


The script can then either process both versions or reject the unsupported one.

defaultBehavior
"defaultBehavior": "Reject"


This determines what happens when an application requests a permission that is not present in the Atruvia classification catalog.

With Reject:

Unknown permission
→ classification stops
→ no application tier is produced
→ no App Registration or template is modified


Example:

Permission: DeviceManagementConfiguration.ReadWrite.All
Type: Role
Resource: Microsoft Graph
Catalog entry: not found

Result: Reject


Reject is the correct default because silently assigning an unknown permission to Tier 1 could under-classify a privileged application.

Potential future values could be:

"defaultBehavior": "Reject"


or:

"defaultBehavior": "RequireManualReview"


But those two values would probably represent the same operational outcome: stop before any Graph write.

We should not support a value such as:

"defaultBehavior": "Tier1"


because that would classify new or unknown permissions automatically without Atruvia review.

resources
"resources": []


This is an array of APIs whose permissions Atruvia has classified.

Microsoft Graph is one resource API, but an App Registration can request permissions from several APIs:

Microsoft Graph
Exchange Online
SharePoint Online
A custom Atruvia API
A third-party API registered in Entra ID


Each resource API has its own application ID and exposes its own permissions.

Conceptually:

{
  "resources": [
    {
      "resourceAppId": "...",
      "displayName": "Microsoft Graph",
      "permissions": []
    },
    {
      "resourceAppId": "...",
      "displayName": "Atruvia Custom API",
      "permissions": []
    }
  ]
}


The application’s effective tier is calculated across permissions from all listed resources.

Resource properties
resourceAppId
"resourceAppId": "00000003-0000-0000-c000-000000000000"


This is the globally defined application ID of the API exposing the permissions.

For Microsoft Graph:

00000003-0000-0000-c000-000000000000


It is not:

the application ID of the application being deployed;
the service principal object ID;
the application object ID;
a tenant-specific object ID.

Microsoft documents how the Microsoft Graph permission information can be retrieved programmatically from the Microsoft Graph service principal:

GET /v1.0/servicePrincipals(appId='00000003-0000-0000-c000-000000000000')
    ?$select=id,appId,displayName,appRoles,oauth2PermissionScopes,resourceSpecificApplicationPermissions


Application permissions are exposed under appRoles, while delegated permissions are exposed under oauth2PermissionScopes.

The classification script uses resourceAppId to find the correct resource service principal and resolve permission names to IDs.

displayName
"displayName": "Microsoft Graph"


This is a human-readable label for the resource API.

It improves:

reviewability;
error messages;
documentation;
troubleshooting.

The technical lookup must use resourceAppId, not displayName, because display names are not the stable identity.

Correct:

Primary key: resourceAppId
Display label: displayName


An error can then say:

Resource: Microsoft Graph
Resource App ID: 00000003-0000-0000-c000-000000000000

permissions
"permissions": []


This is the list of individual permissions classified by Atruvia for the resource API.

Every entry defines:

Which permission?
Which permission type?
Which minimum tier?


The same permission name can potentially exist as both an application permission and a delegated permission with different IDs. The permission type must therefore be part of the key.

Permission properties
permissionName
"permissionName": "User.Read.All"


This is the permission value shown in the Microsoft Graph permission reference and in the Entra admin center.

Microsoft calls this the permission’s value. Examples include:

User.Read.All
User.ReadWrite.All
RoleManagement.ReadWrite.Directory
Application.ReadWrite.All


It identifies the permission in a readable form and allows the desired-state application configuration to remain understandable.

The Microsoft Graph permissions reference gives separate information for the Application and Delegated variants, including:

identifier;
display text;
description;
whether admin consent is required.

However, permissionName alone should not be the permanent technical key because the delegated and application variants can have different IDs.

permissionType
"permissionType": "Role"


This identifies whether the entry is an application permission or a delegated permission.

Microsoft Graph represents them as follows:

JSON value	Microsoft Graph source	MeaningRole	appRoles	Application permission
Scope	oauth2PermissionScopes	Delegated permission
Role
"permissionType": "Role"


This means an application permission.

The application can call the API without a signed-in user, subject to:

configured application permissions;
granted admin consent;
any additional Entra role requirements;
the application’s credential and token.

Example:

{
  "permissionName": "User.ReadWrite.All",
  "permissionType": "Role",
  "tier": 0
}


The Microsoft permissions reference describes application permissions as allowing the application to operate “without a signed-in user.”

Scope
"permissionType": "Scope"


This means a delegated permission.

The application acts on behalf of a signed-in user. Effective access depends on both:

the delegated permission granted to the application;
the permissions and roles of the signed-in user.

Example:

{
  "permissionName": "User.Read.All",
  "permissionType": "Scope",
  "tier": 1
}


Role and Scope are Microsoft Graph’s technical representations. They should not be renamed in the deployment payload.

tier
"tier": 0


This is an Atruvia classification, not a field supplied by Microsoft.

It represents the minimum template tier in which an application requesting this permission may be placed.

Under the current model:

Tier 0 = more privileged
Tier 1 = less privileged than Tier 0


Examples:

{
  "permissionName": "RoleManagement.ReadWrite.Directory",
  "permissionType": "Role",
  "tier": 0
}


means:

Any application requesting the application permission RoleManagement.ReadWrite.Directory must be classified as at least Tier 0.

The value does not mean that the permission is officially categorized as Tier 0 by Microsoft. It means Atruvia reviewed the permission capability and assigned it to Tier 0.

The example classification:

{
  "permissionName": "User.ReadWrite.All",
  "permissionType": "Role",
  "tier": 0
}


is therefore still a proposed Atruvia decision. The Microsoft reference describes what the permission can do, but Atruvia must decide whether that capability belongs to Tier 0 or Tier 1.

Missing property: permissionId

The classification should also include the permission’s immutable identifier from the Microsoft reference:

{
  "permissionId": "<GUID>",
  "permissionName": "User.ReadWrite.All",
  "permissionType": "Role",
  "tier": 0
}


This is important because the application manifest ultimately uses IDs:

{
  "resourceAppId": "00000003-0000-0000-c000-000000000000",
  "resourceAccess": [
    {
      "id": "<permission-guid>",
      "type": "Role"
    }
  ]
}


The recommended technical identity is:

resourceAppId
+ permissionId
+ permissionType


The name remains for human review.

The script should validate that the configured ID and name still correspond to the same permission exposed by the resource service principal.

Example failure:

Configured permission name: User.ReadWrite.All
Configured permission ID: <GUID-A>
Current service-principal permission ID: <GUID-B>

Result: classification catalog mismatch
No Graph write performed

Recommended expanded entry
{
  "permissionId": "<application-permission-guid>",
  "permissionName": "User.ReadWrite.All",
  "permissionType": "Role",
  "tier": 0,
  "classificationReason": "Allows tenant-wide user updates without a signed-in user.",
  "classificationStatus": "Approved",
  "classificationReference": "CID-XXXX"
}

classificationReason

Why Atruvia assigned the permission to that tier.

This is useful because the Microsoft description explains the capability, while this property records Atruvia’s governance decision.

classificationStatus

Possible controlled values:

Proposed
Approved
Deprecated


The classification script should accept only Approved entries for deployment.

classificationReference

The Jira ticket, decision record, or architecture reference approving the classification.

This prevents the catalog from becoming an unexplained list of tier values.

How the application tier is calculated

Assume an application requests:

User.Read.All                  → Tier 1
Group.Read.All                 → Tier 1
Reports.Read.All               → Tier 1
User.ReadWrite.All             → Tier 0


The classification script resolves every permission and produces:

effectiveTier = minimum(1, 1, 1, 0)
effectiveTier = 0


The entire application becomes Tier 0.

The permissions remain together:

Application
├── User.Read.All
├── Group.Read.All
├── Reports.Read.All
└── User.ReadWrite.All

Result: Tier 0 application


The application is then assigned only to:

Bnk-Tier0-01
Bnk-Tier0-02
...


It must not be placed in a Tier-1 template even if a Tier-1 template has free capacity.

Recommended final schema
{
  "schemaVersion": 1,
  "defaultBehavior": "Reject",
  "resources": [
    {
      "resourceAppId": "00000003-0000-0000-c000-000000000000",
      "displayName": "Microsoft Graph",
      "permissions": [
        {
          "permissionId": "<GUID>",
          "permissionName": "User.Read.All",
          "permissionType": "Role",
          "tier": 1,
          "classificationReason": "Tenant-wide read access without a signed-in user.",
          "classificationStatus": "Approved",
          "classificationReference": "CID-XXXX"
        },
        {
          "permissionId": "<GUID>",
          "permissionName": "User.ReadWrite.All",
          "permissionType": "Role",
          "tier": 0,
          "classificationReason": "Tenant-wide modification of user objects without a signed-in user.",
          "classificationStatus": "Approved",
          "classificationReference": "CID-XXXX"
        },
        {
          "permissionId": "<GUID>",
          "permissionName": "RoleManagement.ReadWrite.Directory",
          "permissionType": "Role",
          "tier": 0,
          "classificationReason": "Can modify privileged role-management configuration.",
          "classificationStatus": "Approved",
          "classificationReference": "CID-XXXX"
        }
      ]
    }
  ]
}

Important boundary

The Microsoft Graph permissions reference supplies:

permission name;
application and delegated variants;
identifier;
capability description;
admin-consent requirement.

Atruvia supplies:

tier;
classification reason;
approval status;
decision reference.

The classification script supplies:

validation;
ID resolution;
detection of unknown permissions;
effective application tier;
the permission that caused the highest classification.