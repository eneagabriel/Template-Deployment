# Atruvia Governance Relationships File Audit

## Executive summary

This folder is the operator and runtime package for the Entra ID Governance Relationship Toolkit. It supports
onboarding, discovery, comparison, maintenance updates and narrowly scoped cleanup between one governing tenant
(`Master001`) and one or more governed member tenants.

The recommended Atruvia entry point is:

```powershell
.\Start-GovernanceToolkit.ps1
```

The remaining PowerShell entry points are focused direct operations or compatibility paths. The files below
`GovernanceToolkit\` are shared implementation modules and are not run by themselves. The `AzureApiEngine`
directory is the compiled runtime transport used by the toolkit.

At the time of this audit:

- 21 first-party PowerShell runtime files are present: 13 top-level entry points and 8 shared modules.
- 3 tenant configuration files are present. They are labelled `Entwicklung` or `Integration`; no production
  configuration is included.
- 62 files form the extracted AzureApiEngine runtime; `AzureApiEngine.zip` is its 7.48 MB packaging duplicate.
- The complete working folder is approximately 32.75 MB.
- `GovernanceToolkit.Tests.ps1` and `Invoke-GovernanceHandshake.Tests.ps1` have been removed from the Atruvia
  delivery. They are development-only Pester suites and remain available in earlier Git history; they are now
  maintained outside the delivery folder in `tests/governanceRelationships/` at the repository root.
- No access token, refresh token, client secret or connection string is present in the audited text and configuration
  files.

## Delivery decisions

1. Use [Start-GovernanceToolkit.ps1](./Start-GovernanceToolkit.ps1) as the normal operator entry point.
2. Treat option `[7]` as planned only. The implemented visible options are `[1]` through `[6]`.
3. Treat `New-GovernanceRelationshipRequest.ps1`, `Approve-GovernanceRelationshipRequest.ps1` and
   `Find-GovernanceRelationshipCandidate.ps1` as legacy direct-action compatibility scripts, not as the visible menu
   operations with the same number.
4. Keep the extracted `AzureApiEngine\` directory because the scripts use it at runtime.
5. `AzureApiEngine.zip` is not read by the scripts. It was regenerated from the extracted `AzureApiEngine\` directory
   and verified byte-for-byte across all 62 files. Do not point `-EngineModulePath` at the ZIP; point it at the
   extracted directory.
6. Review the tenant configuration chosen for the Atruvia environment before use. All three included JSON files are
   development or integration examples with empty `tenantId` values, and the toolkit resolves those IDs at runtime.
7. The runtime requires PowerShell 7.6, interactive delegated authentication where a user sign-in is needed, consented
   Microsoft Graph delegated scopes and the documented Entra directory roles.
8. No live Graph validation is part of this audit commit. Offline validation was completed before removing the Pester
   files from the handover.

## First-party operator entry points

| File | Purpose | Delivery classification |
| --- | --- | --- |
| [Start-GovernanceToolkit.ps1](./Start-GovernanceToolkit.ps1) | Interactive Atruvia operator menu and dispatcher. Authenticates Master001 once, keeps the shared engine/session, selects the visible operation, routes to the focused script and renders operation-specific completion and error flows. | Keep. Primary entry point. |
| [Invoke-GovernanceTenantOnboarding.ps1](./Invoke-GovernanceTenantOnboarding.ps1) | Focused visible option `[1]`. Detects not-yet-onboarded configured Members and runs the invitation, initial request, acceptance and verification workflow without processing already-onboarded Members. | Keep. Direct option `[1]` entry point. |
| [Find-GovernanceTenantOnboardingCandidate.ps1](./Find-GovernanceTenantOnboardingCandidate.ps1) | Read-only discovery helper for option `[1]`. Returns a normalized candidate for each configured Member so onboarding prompts do not parse Graph data or console text. | Keep. Supporting discovery entry point. |
| [Get-GovernanceTemplate.ps1](./Get-GovernanceTemplate.ps1) | Read-only visible option `[2]`. Retrieves the complete template collection once, classifies every template locally into a global state (managed, untracked, default, faulty) and returns stable structured objects including nested assignments. The default scope `Managed` keeps the managed-only view; `-TemplateScope All` returns the complete inventory with counters and reports templates left out by a filter. | Keep. Direct discovery entry point. |
| [Get-GovernanceRelationship.ps1](./Get-GovernanceRelationship.ps1) | Read-only visible option `[3]` and historical direct actions 3/4. Inventories all relationships of the Master from one shared live inventory; the configuration only classifies tenants as configured, unconfigured or ambiguous and never removes a relationship. Scopes: all in Master (default), configured Members only, one configured Member; supports active/terminated/all filtering. | Keep. Direct inventory entry point. |
| [Compare-GovernanceRelationship.ps1](./Compare-GovernanceRelationship.ps1) | Read-only visible option `[4]`. Produces the normalized maintenance assessment (Current, Missing, Stale, Orphan, Empty, OtherGroup, DataUnavailable) from a single batched inventory read. | Keep. Source of truth for options `[5]` and `[6]`. |
| [Update-GovernanceRelationship.ps1](./Update-GovernanceRelationship.ps1) | State-changing visible option `[5]`. Builds an auditable Missing/Stale update plan, creates or reuses Requests, accepts them in affected Members, verifies transitions and preserves before/after relationship evidence. | Keep. Direct maintenance update entry point. |
| [Remove-GovernanceRelationshipCandidate.ps1](./Remove-GovernanceRelationshipCandidate.ps1) | State-changing visible option `[6]`. Plans only Orphan/Empty cleanup, revalidates each exact relationship ID, requires an eight-character typed confirmation, performs one exact termination PATCH and requires strict `terminated` verification. `-LegacyCandidateTermination` preserves historical direct action 9. | Keep. Direct cleanup entry point. |
| [New-GovernanceRelationshipRequest.ps1](./New-GovernanceRelationshipRequest.ps1) | Historical direct action 6. Creates Requests for Missing/Stale items. It is not the visible menu option `[6]`. | Keep for transition compatibility; do not advertise as primary. |
| [Approve-GovernanceRelationshipRequest.ps1](./Approve-GovernanceRelationshipRequest.ps1) | Historical direct action 7. Accepts open Governance Requests in a Member and verifies the resulting relationships. It is not the planned visible menu option `[7]`. | Keep for transition compatibility. |
| [Find-GovernanceRelationshipCandidate.ps1](./Find-GovernanceRelationshipCandidate.ps1) | Historical direct action 8. Read-only discovery of legacy Orphan/Empty termination candidates. It is not the state-changing visible option `[6]`. | Keep for transition compatibility and legacy diagnostics. |
| [Invoke-GovernanceRelationship.ps1](./Invoke-GovernanceRelationship.ps1) | Full end-to-end entry point for one or more Members. Runs onboarding/reconciliation and preserves the older broad workflow result contract. | Keep. Use only when the full legacy end-to-end flow is explicitly intended. |
| [Invoke-GovernanceHandshake.ps1](./Invoke-GovernanceHandshake.ps1) | Compatibility entry point for the original one-process, three-phase governance handshake. It contains the broader invitation/request/acceptance/termination workflow and batch orchestration. | Keep for backward compatibility. `Invoke-GovernanceRelationship.ps1` is the clearer end-to-end name. |

## Shared implementation modules

| File | Purpose | Delivery classification |
| --- | --- | --- |
| [GovernanceToolkit/Diagnostics.ps1](./GovernanceToolkit/Diagnostics.ps1) | Central endpoints, scope sets, role names, safety patterns, diagnostic correlation, secret masking, safe property/array access, safe time conversion and Graph error normalization. | Keep. Shared runtime module. |
| [GovernanceToolkit/Engine.ps1](./GovernanceToolkit/Engine.ps1) | Validates and loads AzureApiEngine, owns its lifecycle, resolves tenant IDs and provides the single Graph request/pagination boundary. | Keep. Shared runtime module. |
| [GovernanceToolkit/Authentication.ps1](./GovernanceToolkit/Authentication.ps1) | Decodes token metadata, validates tenant/account/scope identity, owns authentication state and role-token refresh, creates Master/Member sessions and runs capability-specific Master/Member operations. | Keep. Shared runtime module. |
| [GovernanceToolkit/Pim.ps1](./GovernanceToolkit/Pim.ps1) | Reads PIM assignments, resolves directory roles, detects GDAP delegation, activates or renews roles, validates propagation and registers role IDs learned from Master lookups. | Keep. Shared runtime module. |
| [GovernanceToolkit/Templates.ps1](./GovernanceToolkit/Templates.ps1) | Resolves configuration paths, reads and validates tenant configuration, assigns tenant groups/prefixes, manages configured Member identity, compares versions and reads normalized managed templates. | Keep. Shared runtime module. |
| [GovernanceToolkit/Relationships.ps1](./GovernanceToolkit/Relationships.ps1) | Contains Graph operations for invitations, relationships and Requests; option `[4]` assessment; option `[5]` update planning/execution; onboarding; comparison; and the legacy batch workflow. | Keep. Shared business-logic module. |
| [GovernanceToolkit/Termination.ps1](./GovernanceToolkit/Termination.ps1) | Contains termination safety primitives, the legacy cleanup flow and the complete visible option `[6]` planner/classifier/revalidator/executor/verifier/result model. | Keep. Shared termination module. |
| [GovernanceToolkit/Console.ps1](./GovernanceToolkit/Console.ps1) | Presentation and interaction layer: logging, menus, scope/filter selection, prompts, comparison/update/cleanup plans, impact snapshots, summaries and error navigation. | Keep. Shared UI module. |

The module loading order is important and is applied consistently by the entry scripts:

`Diagnostics.ps1` -> `Console.ps1` -> `Engine.ps1` -> `Authentication.ps1` -> `Pim.ps1` ->
`Templates.ps1` -> `Relationships.ps1` -> `Termination.ps1`.

## Documentation and configuration

| File | Purpose | Delivery classification |
| --- | --- | --- |
| [README.md](./README.md) | Operator and implementation documentation: menu map, direct entry points, setup, scopes, roles, workflows, result contracts, troubleshooting, permissions, known limits and live/offline validation notes. | Keep. Main handover documentation. |
| [ATRUVIA-FILE-AUDIT.md](./ATRUVIA-FILE-AUDIT.md) | This release-audit map. Explains each first-party file, the configuration examples, the binary package and the cleanup decision. | Keep. Handover index. |
| [6hys28.onmicrosoft.com/governanceRelationships.json](./6hys28.onmicrosoft.com/governanceRelationships.json) | Development/lab configuration used in README examples and prior live-like verification. Contains two Member labels and no stored tenant IDs. | Keep only if the lab/demo environment is part of the handover; otherwise remove before a production-only package. |
| [bankenit00003681e06.onmicrosoft.com/governanceRelationships.json](./bankenit00003681e06.onmicrosoft.com/governanceRelationships.json) | Older Atruvia BankenIT development configuration. The same test Member currently appears in both the Bank and Inhouse groups, so this is not a valid final tenant mapping. | Keep as historical development reference only; do not use for an operational run until the duplicate-group mapping is resolved. |
| [bankenit00003681n06.onmicrosoft.com/governanceRelationships.json](./bankenit00003681n06.onmicrosoft.com/governanceRelationships.json) | Atruvia BankenIT integration configuration containing Bank, Inhouse and Resource Member groups. | Keep if this is the intended integration environment. It is the most complete Atruvia-oriented configuration in the folder. |

No configuration file contains `iamStage = "Produktion"`, credentials or pre-resolved tenant IDs. Configuration is not a
secret store; it is a mapping of tenant domains and group membership. Select the correct file explicitly for every
direct run. Do not silently use a development mapping in a production session.

## AzureApiEngine package

| File | Purpose | Delivery classification |
| --- | --- | --- |
| [AzureApiEngine.zip](./AzureApiEngine.zip) | Regenerated compressed copy of the extracted `AzureApiEngine\` directory. It contains the same 62-file engine build byte-for-byte and is not loaded by the scripts. | Optional packaging copy; retained in this package. |
| [AzureApiEngine/AzureApiEngine.psd1](./AzureApiEngine/AzureApiEngine.psd1) | PowerShell module manifest (module 1.0.0, Atruvia AG). Lists exported cmdlets and required assembly/type/format files. | Keep with engine runtime. |
| [AzureApiEngine/AzureApiEngine.dll](./AzureApiEngine/AzureApiEngine.dll) | Compiled AzureApiEngine binary used by the toolkit. | Keep. Required runtime binary. |
| [AzureApiEngine/AzureApiEngine.deps.json](./AzureApiEngine/AzureApiEngine.deps.json) | .NET dependency manifest consumed when the module loads. | Keep. Runtime metadata. |
| [AzureApiEngine/AzureApiEngine.format.ps1xml](./AzureApiEngine/AzureApiEngine.format.ps1xml) | PowerShell output formatting definitions for engine objects. | Keep with engine manifest. |
| [AzureApiEngine/AzureApiEngine.types.ps1xml](./AzureApiEngine/AzureApiEngine.types.ps1xml) | PowerShell type definitions for engine objects. | Keep with engine manifest. |
| [AzureApiEngine/AzureApiEngine.xml](./AzureApiEngine/AzureApiEngine.xml) | XML command help generated for the binary cmdlets. | Keep for operator/developer help. |
| [AzureApiEngine/AzureApiEngine.pdb](./AzureApiEngine/AzureApiEngine.pdb) | Debug symbol file. Not needed to execute the toolkit, but part of the supplied engine build. | Optional; retained for traceable support. |
| [AzureApiEngine/Microsoft.ApplicationInsights.dll](./AzureApiEngine/Microsoft.ApplicationInsights.dll) | Application telemetry dependency used by the engine's .NET dependencies. | Keep with supplied build unless the engine owner republishes a reduced package. |
| [AzureApiEngine/Microsoft.Identity.Client.dll](./AzureApiEngine/Microsoft.Identity.Client.dll) | MSAL public-client authentication implementation. | Keep. Required for interactive authentication. |
| [AzureApiEngine/Microsoft.IdentityModel.Abstractions.dll](./AzureApiEngine/Microsoft.IdentityModel.Abstractions.dll) | Identity-model abstraction dependency. | Keep with supplied build. |
| [AzureApiEngine/Microsoft.Win32.Registry.AccessControl.dll](./AzureApiEngine/Microsoft.Win32.Registry.AccessControl.dll) | Windows registry access-control support dependency. | Keep with supplied build. |
| [AzureApiEngine/Newtonsoft.Json.dll](./AzureApiEngine/Newtonsoft.Json.dll) | JSON serialization dependency. | Keep with supplied build. |
| [AzureApiEngine/System.CodeDom.dll](./AzureApiEngine/System.CodeDom.dll) | .NET CodeDom compatibility dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Configuration.ConfigurationManager.dll](./AzureApiEngine/System.Configuration.ConfigurationManager.dll) | .NET configuration-system compatibility dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Diagnostics.EventLog.dll](./AzureApiEngine/System.Diagnostics.EventLog.dll) | Event-log support dependency. | Keep with supplied build. |
| [AzureApiEngine/System.DirectoryServices.dll](./AzureApiEngine/System.DirectoryServices.dll) | Directory-services compatibility dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Management.dll](./AzureApiEngine/System.Management.dll) | Windows/System.Management support dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Security.Cryptography.Pkcs.dll](./AzureApiEngine/System.Security.Cryptography.Pkcs.dll) | PKCS cryptography dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Security.Cryptography.ProtectedData.dll](./AzureApiEngine/System.Security.Cryptography.ProtectedData.dll) | Protected-data cryptography dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Security.Permissions.dll](./AzureApiEngine/System.Security.Permissions.dll) | .NET code/security permission compatibility dependency. | Keep with supplied build. |
| [AzureApiEngine/System.Windows.Extensions.dll](./AzureApiEngine/System.Windows.Extensions.dll) | Windows extension dependency. | Keep with supplied build. |

### Exact platform-runtime payload

These files are binaries shipped by the AzureApiEngine build for multiple operating systems and architectures. They are
not hand-written toolkit source. Do not delete individual files from a retained engine build; request a reduced,
revalidated build from the engine owner if Atruvia decides that only Windows x64 is required.

| File | Purpose |
| --- | --- |
| `AzureApiEngine/runtimes/linux-arm/native/libpsl-native.so` | Linux ARM native PowerShell runtime support. |
| `AzureApiEngine/runtimes/linux-arm64/native/libpsl-native.so` | Linux ARM64 native PowerShell runtime support. |
| `AzureApiEngine/runtimes/linux-musl-x64/native/libpsl-native.so` | Linux musl x64 native PowerShell runtime support. |
| `AzureApiEngine/runtimes/linux-x64/native/libpsl-native.so` | Linux x64 native PowerShell runtime support. |
| `AzureApiEngine/runtimes/osx/native/libpsl-native.dylib` | macOS native PowerShell runtime support. |
| `AzureApiEngine/runtimes/unix/lib/net8.0/System.Management.Automation.dll` | Unix .NET 8 PowerShell automation runtime. |
| `AzureApiEngine/runtimes/unix/lib/netstandard1.6/Microsoft.Management.Infrastructure.dll` | Unix management-infrastructure compatibility runtime. |
| `AzureApiEngine/runtimes/win-arm/lib/net5.0/getfilesiginforedistwrapper.dll` | Windows ARM PowerShell signing-information wrapper. |
| `AzureApiEngine/runtimes/win-arm/native/getfilesiginforedist.dll` | Windows ARM native signing-information component. |
| `AzureApiEngine/runtimes/win-arm/native/PowerShell.Core.Instrumentation.dll` | Windows ARM PowerShell instrumentation component. |
| `AzureApiEngine/runtimes/win-arm/native/pwrshplugin.dll` | Windows ARM PowerShell plugin component. |
| `AzureApiEngine/runtimes/win-arm64/lib/net5.0/getfilesiginforedistwrapper.dll` | Windows ARM64 PowerShell signing-information wrapper. |
| `AzureApiEngine/runtimes/win-arm64/lib/netstandard1.6/microsoft.management.infrastructure.dll` | Windows ARM64 managed management-infrastructure runtime. |
| `AzureApiEngine/runtimes/win-arm64/lib/netstandard1.6/microsoft.management.infrastructure.native.dll` | Windows ARM64 native management-infrastructure bridge. |
| `AzureApiEngine/runtimes/win-arm64/native/getfilesiginforedist.dll` | Windows ARM64 native signing-information component. |
| `AzureApiEngine/runtimes/win-arm64/native/microsoft.management.infrastructure.native.unmanaged.dll` | Windows ARM64 unmanaged management-infrastructure component. |
| `AzureApiEngine/runtimes/win-arm64/native/PowerShell.Core.Instrumentation.dll` | Windows ARM64 PowerShell instrumentation component. |
| `AzureApiEngine/runtimes/win-arm64/native/pwrshplugin.dll` | Windows ARM64 PowerShell plugin component. |
| `AzureApiEngine/runtimes/win-x64/lib/net5.0/getfilesiginforedistwrapper.dll` | Windows x64 PowerShell signing-information wrapper. |
| `AzureApiEngine/runtimes/win-x64/lib/netstandard1.6/microsoft.management.infrastructure.dll` | Windows x64 managed management-infrastructure runtime. |
| `AzureApiEngine/runtimes/win-x64/lib/netstandard1.6/microsoft.management.infrastructure.native.dll` | Windows x64 native management-infrastructure bridge. |
| `AzureApiEngine/runtimes/win-x64/native/getfilesiginforedist.dll` | Windows x64 native signing-information component. |
| `AzureApiEngine/runtimes/win-x64/native/microsoft.management.infrastructure.native.unmanaged.dll` | Windows x64 unmanaged management-infrastructure component. |
| `AzureApiEngine/runtimes/win-x64/native/PowerShell.Core.Instrumentation.dll` | Windows x64 PowerShell instrumentation component. |
| `AzureApiEngine/runtimes/win-x64/native/pwrshplugin.dll` | Windows x64 PowerShell plugin component. |
| `AzureApiEngine/runtimes/win-x86/lib/net5.0/getfilesiginforedistwrapper.dll` | Windows x86 PowerShell signing-information wrapper. |
| `AzureApiEngine/runtimes/win-x86/lib/netstandard1.6/microsoft.management.infrastructure.dll` | Windows x86 managed management-infrastructure runtime. |
| `AzureApiEngine/runtimes/win-x86/lib/netstandard1.6/microsoft.management.infrastructure.native.dll` | Windows x86 native management-infrastructure bridge. |
| `AzureApiEngine/runtimes/win-x86/native/getfilesiginforedist.dll` | Windows x86 native signing-information component. |
| `AzureApiEngine/runtimes/win-x86/native/microsoft.management.infrastructure.native.unmanaged.dll` | Windows x86 unmanaged management-infrastructure component. |
| `AzureApiEngine/runtimes/win-x86/native/PowerShell.Core.Instrumentation.dll` | Windows x86 PowerShell instrumentation component. |
| `AzureApiEngine/runtimes/win-x86/native/pwrshplugin.dll` | Windows x86 PowerShell plugin component. |
| `AzureApiEngine/runtimes/win/lib/net8.0/Microsoft.PowerShell.CoreCLR.Eventing.dll` | Generic Windows PowerShell/CoreCLR eventing assembly. |
| `AzureApiEngine/runtimes/win/lib/net8.0/Microsoft.Win32.Registry.AccessControl.dll` | Generic Windows .NET 8 registry ACL assembly. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.Diagnostics.EventLog.dll` | Generic Windows .NET 8 event-log assembly. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.Diagnostics.EventLog.Messages.dll` | Generic Windows event-log message resources. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.DirectoryServices.dll` | Generic Windows .NET 8 directory-services assembly. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.Management.Automation.dll` | Generic Windows PowerShell automation runtime. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.Management.dll` | Generic Windows System.Management runtime. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.Security.Cryptography.Pkcs.dll` | Generic Windows PKCS runtime. |
| `AzureApiEngine/runtimes/win/lib/net8.0/System.Windows.Extensions.dll` | Generic Windows-specific .NET extension runtime. |

The remaining root-level engine assemblies are listed in the previous table. Together they make up the 62-file
`AzureApiEngine\` runtime.

## Removed development-only files

| Removed file | Reason |
| --- | --- |
| `GovernanceToolkit.Tests.ps1` | Pester suite for launcher routing, direct-script integration, menu rendering and mocked engine behavior. Valuable in a development branch, but not needed by Atruvia operators and not a runtime dependency. |
| `Invoke-GovernanceHandshake.Tests.ps1` | Large Pester suite for low-level PowerShell functions, safety invariants and offline Graph simulations. Not part of the installed toolkit and not needed at runtime. |

The removed files are still recoverable from Git history. The following validation was completed before removal:

| Validation | Result |
| --- | --- |
| Governance handshake Pester suite | 1444 passed, 0 failed, 1 intentional skip |
| Toolkit/menu Pester suite | 291 passed, 0 failed |
| AzureApiEngine .NET suite | 104 passed, 0 failed |
| PSScriptAnalyzer with the repository rule set | 0 findings |
| Regenerated AzureApiEngine ZIP against extracted runtime | 62/62 files matched by SHA-256 |
| `git diff --check` | Clean |

## Atruvia presentation

The concise operator story is:

1. Launch `Start-GovernanceToolkit.ps1`.
2. Select the Master FQDN and the intended environment configuration file.
3. Sign in to Master001 and let the toolkit validate the Master role and the consented scopes.
4. Choose one visible operation:
   - `[1]` onboard a not-yet-managed Member;
   - `[2]` inventory managed templates;
   - `[3]` inventory relationships;
   - `[4]` compare desired and actual state;
   - `[5]` update Missing/Stale relationships;
   - `[6]` safely terminate only approved Orphan/Empty relationships;
   - `[7]` is not implemented and remains a planned entry.
5. Review the operation-specific plan before any write operation. For `[6]`, `[F]` only authorizes revalidation and
   individual confirmations; each relationship still requires its own typed eight-character confirmation.

Tokens remain in process memory. No token, authorization header or response body is written into structured result
diagnostics. All state changes are confined to the explicit Graph operation selected by the operator.

## Open release checks

Before a production handover:

- choose and validate one Atruvia configuration file;
- correct or remove the obsolete e06 duplicate-group mapping;
- decide whether the `6hys28` lab configuration belongs in the production package;
- decide whether the delivery should retain the byte-identical ZIP copy in addition to the extracted engine directory;
- run one controlled Atruvia validation for the exact tenant, roles, scopes and Graph data shape;
- execute `Unblock-File` on supplied binaries if Windows marks the downloaded package as untrusted;
- obtain the same AzureApiEngine build approval required by the engine owner.
