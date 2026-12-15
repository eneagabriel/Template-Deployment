# AzureApiEngine and Set-EntraDomainFederation: evaluation for the governance handshake

Status: 19 November 2026. Reviewed: the engine export [azureapiengine-main@39321808e97](../../azureapiengine-main@39321808e97/), [Set-EntraDomainFederation.txt](../../Set-EntraDomainFederation.txt) and [Invoke-GovernanceHandshake.ps1](../../Template-Deployment-Atruvia/governanceRelationships/Invoke-GovernanceHandshake.ps1). Companion script for the lab run (called the spike below): `Test-GovernanceEngineFit.ps1`.

> Hinweis: Die Evaluationsskripte `Test-GovernanceEngineFit.ps1`, `Test-GovernanceEngineFit.Tests.ps1` und
> `Run-GovernanceEngineFit.ps1` wurden entfernt. Der Spike ist abgeschlossen und abgelehnt; dieses Dokument bleibt
> als Entscheidungsnachweis erhalten, damit die Bewertung nicht erneut durchgeführt werden muss. Die unten
> genannten Befehle sind daher historisch.

Evidence tags: **[V]** verified here (build, unit tests, experiment, offline harness), **[C]** read in the source, **[D]** from the daily or Microsoft Learn, **[L]** needs a live check in the lab.

## 1. Summary

1. The two sources are two uses of one engine. *Set-EntraDomainFederation* is an unattended mass job: app-only tokens from service principals in a Storage Table catalog, one loop over many tenants. The handshake is interactive: one delegated user token per tenant. The engine supports both modes; only the interactive one matters for the handshake [C].
2. The combined logic keeps our handshake logic (PIM, invitation, reconciliation), replaces `Connect-MgGraph` and `Invoke-MgGraphRequest` by the engine, and takes the orchestration from *Set-EntraDomainFederation*: tenant input, one isolated try/catch per tenant, a fixed result vocabulary, a summary and `-WhatIf` pass-through (section 3).
3. Gain: one process holds one token per tenant, isolated by tenant [V]. The second terminal, the run folder and the JSON status files are no longer needed. The engine uses neither the Windows broker nor a token cache on disk, so the 24-hour stale broker token from the README does not occur; a new process always starts with an empty cache [C].
4. Gaps that mattered in the original export: no force refresh or claims challenge, and a token requested with `-Scopes` is stored under a key the pipeline never reads, so only the default scope works [V]. The local integration build exposes the selected account in the `Account` output property and supports an optional `-LoginHint`; the handshake wrappers intentionally do not pass that hint because the browser still permits account switching. The wrappers instead enforce the token tenant and scopes after sign-in and the same UPN on a renewed sign-in. The default retry policy retries every HTTP error five times (about 30 s for a 403) [V]. `Wait-AzureApiResult` can return an empty list [V]. Interactive tokens are not renewed [V].
5. Verified live on 19 November 2026 [V]: system-browser sign-in worked for one governing and one governed lab tenant, both tokens contained `amr: mfa`, the default scope carried all required delegated permissions, PIM self-activation was accepted without an extra prompt, the original token remained stale, a second sign-in added the role to `wids`, both Tenant Governance calls then returned HTTP 200, and two tenant tokens worked concurrently in one process.
6. Recommendation: the engine fit gate passed. Port the connection and transport seams into the handshake, retain the business logic, and keep Phase 2 as a separate implementation after the Phase-1 adapter is covered.

## 2. The two sources

| | AzureApiEngine | Set-EntraDomainFederation.txt |
|---|---|---|
| What | C# binary module for PowerShell (net10.0, MSAL.NET 4.84.1, 14 cmdlets) | One script (1,552 lines) that creates or refreshes domain federation in many tenants |
| Identity | Interactive: MSAL public client, system browser, in-memory cache, default client `14d82eec-...` (the one of `Connect-MgGraph`). App-only: secret, certificate, or a service principal from the Storage Table catalog | App-only: `New-AzureApiEngine -StorageTableConfig ... -DefaultServicePrincipalName SPNCLOUDIDENTITYAUTOMATION`, then `Register-AzureApiTenant -ServicePrincipalDisplayName` per tenant |
| Transport | Queue, workers, per-tenant scheduler, retry with `Retry-After`, circuit breaker, auto paging, optional Graph batching | Synchronous `Invoke-AzureApiRequest -TimeoutSeconds 60` in a sequential loop; `-Concurrency 2` brings no parallelism there |
| Verified here | Builds with 0 errors; 100 of 100 unit tests pass [V] | Read only; it needs `CloudIdentity.Common` and the catalog, which are not in the folder |
| Fit for the handshake | The sign-in and transport layer | The orchestration and safety patterns. Its identity mode does not fit: the Learn page of `governanceInvitation` (get) lists only `TenantGovernance-Invitation.Read.All` as application permission, the write permission is delegated only [D] |

## 3. The combined logic

### 3.1 Layers and where each comes from

```text
 inputs        governing tenant, governed tenants or -ConfigurationPath, -ActivationRole, -WhatIf   <- Set-EntraDomainFederation (input parsing, bulk guard)
 engine        New-AzureApiEngine, Start; try/finally with Stop and Remove                           <- Set-EntraDomainFederation (life cycle) + AzureApiEngine
 identity      interactive: Connect-AzureApiEngine per tenant                                        <- AzureApiEngine
               app-only:    Register-AzureApiTenant per tenant (mass jobs only)                      <- AzureApiEngine + Set-EntraDomainFederation
 transport     Invoke-AzureApiRequest (single step) or Add-AzureApiRequest + Get-AzureApiResult      <- AzureApiEngine
 tenant steps  connect, role, plan, invite, confirm (one function each, each returns an action)      <- our handshake logic
 results       Add-Result and Add-Failure, list with index, summary, exit code                       <- Set-EntraDomainFederation
```

### 3.2 Two modes

| | Mode A: mass job | Mode B: handshake |
|---|---|---|
| Used for | Consent provisioning (3.7), later template roll-out, reads across all tenants | Phase 1 invitation, Phase 2 request and acceptance |
| Identity | Catalog service principal per tenant, unattended | Operator, delegated, role activated through PIM |
| Runs | Local now, Azure Function later | Local only: the invitation write is delegated only [D], and the daily decided the scripts stay local |
| Reference | Set-EntraDomainFederation.txt as it is | This document and the companion script |

### 3.3 The handshake on the engine (mode B)

```text
 Invoke-GovernanceHandshake -GoverningTenantFqdn G -GovernedTenantFqdn M1,M2 -ActivationRole <role> [-WhatIf]

 1  Validate input, resolve tenant IDs (Resolve-AzureTenantId), refuse G = M.
 2  Engine G: New-AzureApiEngine -DisableBatch -RetryPolicyConfig <429 and 5xx only>, Start-AzureApiEngine.
 3  G: Connect-AzureApiEngine (interactive, default scope) -> claims (tid, scp, amr, wids)
      -> role state (active or eligible) -> activate if eligible (-WhatIf: report only)
      -> role not in the token? fresh token (3.5) -> read settings (canReceiveInvitations).
 4  Plan all members read-only with the G token: relationship lookup -> onboarding or reconciliation.
 5  For each member M, one after the other, failures isolated by try/catch:
      Engine M: Connect (interactive) -> claims -> role state -> activate -> fresh token if needed
      onboarding:     reuse a valid invitation or POST one (M token), confirm in G (G token, same process)
      reconciliation: report ready (Phase 2: request in G, acceptance in M)
      result action:  invited, reused, ready, would-invite, skipped or failed
      Remove engine M (drops the member token).
 6  Summary: counts per action and one line per member; exit code 1 if any member failed.
 7  finally: Stop and Remove engine G.
```

No second terminal, no run folder, no JSON status files, no `Wait-ForEnter`. The reads in step 4 and the checks of several members can run in parallel through the global result queue; the sign-ins stay sequential because each needs the operator.

### 3.4 Where our code changes

| Today in `Invoke-GovernanceHandshake.ps1` | With the engine |
|---|---|
| `Connect-GovernanceTenant` (`Connect-MgGraph`, WAM or device code) | `Connect-AzureApiEngine -Engine -TenantId <guid>`; no device code, no WAM |
| `Assert-GraphContext` (`Get-MgContext`: tenant, scopes) | `EffectiveTenant` of the connect result plus the `tid` and `scp` claims |
| `Invoke-Graph` (`Invoke-MgGraphRequest` with own retry) | `Invoke-AzureApiRequest -TenantId`; 429, 5xx and `Retry-After` by the engine; propagation of 403 and 404 as `StatusCodeRule` |
| `Get-GraphCollection` (nextLink loop) | Auto paging with `-ValueFlattening Flatten` |
| `Get-AccessTokenClaims` (`HttpResponseMessage` trick) | Silent `Engine.Msal.AcquireInteractiveAsync` and a local JWT decode, as in the spike |
| Master and member terminals, `master-context.json`, `member-status.json` | One process, one loop, one result list |
| Account selection | Let the operator choose; do not pass `Connect-AzureApiEngine -LoginHint`. Validate token `tid` and `scp`, print the actual account, and require the same UPN on a renewed sign-in |
| `-UseDeviceCode` and the stale-token branches for WAM | Not needed; see the token strategy in 3.5 |
| `Disconnect-GovernanceSession` | `Remove-AzureApiEngine`; nothing is persisted, tokens live as long as the engine object |

The seam is small: `Invoke-Graph` is documented as the only place with `Invoke-MgGraphRequest`, and `Connect-GovernanceTenant` with `Assert-GraphContext` are the only sign-in code. The business functions (PIM, invitations, reconciliation) call only these. If `Invoke-Graph` takes the tenant from a script-level "active tenant" that the loop switches, those functions stay unchanged.

### 3.5 After the activation: a token that contains the role

PIM shows a role at once, but the claim `wids` appears only in tokens issued after the role is effective (README, [D]).

| | Strategy | Prompts per tenant | With the unchanged engine | Note |
|---|---|---|---|---|
| S1 | Activate in the Entra admin center, then start the script | 1 | yes | The engine has no broker cache, so the first sign-in of a new process is issued after the activation [C]. This removes the main stale-token trap of the WAM path. |
| S2 | The script activates, then signs in a second time through a new MSAL client | 2 | yes (the spike does this) | Another redirect-URI string selects a new public client with an empty cache. Browser single sign-on may shorten the second prompt. |
| S3 | The script activates, then renews the token with the refresh token | 1 | no: needs `-ForceRefresh` (request 2) | Not verified that a refreshed token carries the new `wids` [L]. |
| S4 | Wait until the old token expires | 1 | yes | Not practical; the lifetime is unknown until the lab run (the spike prints it). |

### 3.6 One engine or two

Tokens are keyed by tenant, so one engine can hold both [V]. The proposal from the daily (one engine for the governing tenant, one for the governed tenants) is the better layout for the production script: the governing engine lives for the whole run, a governed engine is created per member and removed after that member. This bounds the lifetime of each member token, in particular while `Global Administrator` is active, and drops its refresh token. The spike uses one engine because it only reads.

### 3.7 Mode A sketch: consent provisioning

The OAuth scope that "a service principal in each tenant can add centrally" is a delegated permission grant for the Graph CLI client. In the style of *Set-EntraDomainFederation* (catalog service principal, loop over tenants, `-WhatIf`, actions `added`, `updated`, `unchanged`, `would-add`, `would-update`, `failed`):

```text
 per tenant (service principal from the catalog; assumption: it holds DelegatedPermissionGrant.ReadWrite.All)
   client   = GET /servicePrincipals(appId='14d82eec-204b-4c2f-b7e8-296a70dab67e')   (POST /servicePrincipals {appId} if missing)
   resource = GET /servicePrincipals(appId='00000003-0000-0000-c000-000000000000')   (Microsoft Graph)
   grant    = GET /oauth2PermissionGrants?$filter=clientId eq '<client.id>' and resourceId eq '<resource.id>' and consentType eq 'AllPrincipals'
   none     -> POST  /oauth2PermissionGrants {clientId, consentType: AllPrincipals, resourceId, scope: '<space separated>'}   added
   missing  -> PATCH /oauth2PermissionGrants/<id> {scope: <union>}                                                            updated
   complete -> nothing                                                                                                        unchanged
```

This is a sketch, not verified: it needs the permission on the service principal and the TenantGovernance scopes in the Microsoft Graph service principal of every tenant. The companion script checks the result from the user side (`consent-scopes`).

## 4. Fit against the decisions of 18 November

| # | Decision | Engine and companion script | Status |
|---|---|---|---|
| 1 | Consent is pre-provisioned by Atruvia | The default client is the Graph CLI app, so its grant applies. The pipeline can only use the default scope, which returns the consented scopes; the script lists missing ones. | [L] first check of the lab run |
| 2 | The role is eligible, only activation is needed | PIM calls go through `Invoke-AzureApiRequest` unchanged. | [V] offline, [L] live |
| 3 | The role comes from an argument, no fallback | `-ActivationRole` with the two values; implemented in the companion script. The handshake script still has the auto-detection. | open in the handshake script |
| 4 | Evaluate the internal module; only the interactive part | This document. Storage Table and catalog are not used. | done |
| 5 | Scripts stay local; Azure Functions later | The handshake stays local. The engine's app-only mode and *Set-EntraDomainFederation* are the Functions-ready part. Open: PowerShell 7.6 on the Function app and the `types.ps1xml` casing (F10). | consistent |
| 6 | MFA on activation unresolved | The script prints `amr` and `acrs` and the activation result. The engine has no `-Claims`; if `amr` lacks `mfa`, the activation fails with `MfaRule` and only a claims challenge helps (request 3). | [L] |
| 7 | Report on two simultaneous tokens | Section 6. | done |

## 5. Findings

| # | Finding | Evidence | Consequence |
|---|---|---|---|
| F1 | A token from `Connect-AzureApiEngine -Scopes` is stored per requested scope, but Graph requests always look up `https://graph.microsoft.com/.default`. After `-Scopes User.Read.All` the next request fails with "No token path available". Sample 07 of the engine is affected. | [V] E1, [C] connect cmdlet and routing policy | Connect without `-Scopes`. That needs the consent to be pre-provisioned; if the default scope does not return the TenantGovernance scopes, request 4 is the fallback. |
| F2 | Several tenants in one engine are isolated. The GUID and the mapped domain resolve to the same token; an unmapped alias or a tenant without a token fails and never uses another tenant's token. | [V] E2, offline harness | Pass the tenant GUID to every engine call. |
| F3 | A second `Connect-AzureApiEngine` (or `AcquireInteractiveAsync` with the same tenant, client and redirect URI) is answered silently from the MSAL cache, so a token issued before a PIM activation comes back. The original export has no `-ForceRefresh` or `-Claims`; `-LoginHint` and `Account` are implemented in the local build, but the wrappers intentionally do not pass the hint. | [C] `MultiTenantMsalProvider`, [V] compile/unit tests | Section 3.5; requests 2 and the remaining claims part of request 3. |
| F4 | A stored interactive token is ignored five minutes before expiry and nothing renews it; the next call fails with "No token path". No CAE client capability is set, so tokens are short-lived (typically about an hour). | [V] E3, [C] | Long runs must reconnect; request 5. |
| F5 | The default policy retries every HTTP error (400, 403, 404 and so on) up to five times with backoff: the status rules cover only 429 and 502 to 504, every other status falls under `DefaultMaxAttempts`. A simulated 403 took 30.9 s and five calls with the Default profile, 5.9 s and three calls with LowLatency, 34.9 s and five calls with HighThroughput. | [V] measured, [C] `ForProfile` | Create the engine with `DefaultMaxAttempts = 1` plus rules (the spike does); add 403 or 404 rules only where propagation is expected (request 6). |
| F6 | `Wait-AzureApiResult` returns an empty list when the request finished before the wait started: the engine removes the tracker when the group completes, and `WaitForParentCompletionAsync` treats an unknown parent as "no results". The result is lost for `-PassThru` handles; with the global queue it is still readable there. `Invoke-AzureApiRequest` makes the same call right after enqueueing; the window is a few microseconds and was not hit in hundreds of calls. | [V] E6, [C] `PushResult` | Fan out through the global result queue (`Add-AzureApiRequest` without `-PassThru`, then `Get-AzureApiResult`), as the spike does. Request 1. |
| F7 | The circuit breaker opens after 8 consecutive final HTTP errors per tenant and API for 30 s; further calls return `StatusCode 0` without HTTP traffic. | [V] E5 | Keep propagation retries below 8 final failures per tenant. |
| F8 | Sign-in uses the system browser with `http://localhost`. There is no broker (WAM), no device code and no control of prompt or login hint. A Conditional Access policy that requires a compliant or joined device cannot be satisfied this way. | [C] source search; effect [L] | The lab run in a production-like tenant decides (gate in 7.3). |
| F9 | Calling .NET methods from PowerShell: `$null` for a string parameter becomes an empty string. Passed as `redirectUri` it selects another MSAL client, so a "silent" call turns into a prompt. Use `[System.Management.Automation.Language.NullString]::Value`. | [V] found by the offline harness | Applies to every direct call of `Engine.Msal.AcquireInteractiveAsync`. |
| F10 | Runtime and packaging: the DLL targets net10.0, so PowerShell 7.6 is required, while the manifest says 7.2. The folder is source only (the MSAL and IdentityModel DLLs are missing). A downloaded folder carries the Mark of the Web, and `Import-Module` fails on RemoteSigned until `Unblock-File`. The manifest names `AzureApiEngine.Types.ps1xml`, the file is `AzureApiEngine.types.ps1xml` (fails on case-sensitive file systems such as a Linux Function). PowerShell 7.4 and 7.5 left support on 10 November 2026; 7.6 is supported until 14 November 2028. | [V] import, [D] lifecycle | Our scripts that use the engine: `#Requires -Version 7.6`. |
| F11 | Build hygiene: NuGet reports `System.Security.Cryptography.Pkcs 8.0.1` (high and moderate advisories) as a transitive dependency of the `System.Management.Automation 7.4.6` compile reference. It is not part of the build output. | [V] `dotnet list package --vulnerable --include-transitive` | Ask for `PrivateAssets=all` on that reference. |
| F12 | Logging: no log message contains a token value; request bodies appear at Trace level. "Eventual consistency" in the engine means the generic retry of F5; there is no `ConsistencyLevel` handling (pass the header per request). | [V] source search | Keep the log level at Information for real runs. |

## 6. Report: two simultaneous tokens

- Engine side: no interference. Tokens are stored per tenant and scope; the connect call registers the GUID-to-domain mapping [V, E2]. In the offline harness (10 scenarios) two tenants were connected and requests for both were in flight at the same time; every answer belonged to its own tenant, and a request for an unconnected tenant ended with "No token path available" instead of using the other token [V].
- Today's script: the problem is the single Graph context per process and the broker, which is why the second terminal exists.
- Local mitigation [V]: the fit script does not pass a hint. It prints the actual account, validates the token's expected tenant and required scopes before Graph, and requires the same UPN on a renewed sign-in. Still open [L]: guest-account normalization and Conditional Access may differ per tenant.

## 7. Verification and lab evaluation

### 7.1 Verified here

- Build in a temporary copy: 0 errors, 4 NuGet warnings; 100 of 100 unit tests pass.
- Six throw-away tests against the real identity coordinator, token store and retry policy: E1 token key (F1), E2 two tenants (F2), E3 expiry (F4), E4 a 403 with `DefaultMaxAttempts = 1` (final, one call) and with a 403 rule (retried, three calls for two 403s) (F5), E5 circuit breaker (F7), E6 lost wait result (F6).
- Offline harness: the companion script against the real engine DLL with a simulated sign-in and simulated Graph answers, 10 scenarios (read-only, activation, `-WhatIf`, role already active, missing consent, missing MFA, not eligible, stale token, wrong-tenant guard, summary). All assertions hold. It found one defect in the script (F9).
- PSScriptAnalyzer: no warnings or errors; the failure paths (missing module, invalid or duplicate tenant) end with a clear message and exit code 1.
- The patch sketch in appendix B compiles against MSAL 4.84.1 and the 100 unit tests still pass.
- Live lab run on 19 November 2026: two explicit accounts matched their login hints, both tokens contained MFA,
  the governing tenant had all 8 required scopes, the member had all 5 required scopes, TGA was eligible in both
  tenants, self-activation returned `Provisioned` in both, the cached tokens lacked `wids`, the second interactive
  sign-in added `wids`, both follow-up Tenant Governance calls returned HTTP 200, and the parallel two-tenant probe
  passed with isolated results. Total: 4 interactive sign-ins and 18 pass / 4 informational warnings / 0 failures.

### 7.2 Not verified

The fit test does not prove the full governance-relationship lifecycle: invitation write and master confirmation,
request creation, member acceptance, policy-template reconciliation, relationship termination, group-based role
claim behavior, guest-account normalization, or all production Conditional Access variants.

### 7.3 Lab run and decision gate

1. Prepare: PowerShell 7.6; a module folder that contains `AzureApiEngine.dll`, `Microsoft.Identity.Client.dll` and `Microsoft.IdentityModel.Abstractions.dll`; `Get-ChildItem <folder> -Recurse | Unblock-File`.
2. Read-only run (two interactive sign-ins):

   ```powershell
   $params = @{
       GoverningTenantFqdn = '<governing>.onmicrosoft.com'
       GovernedTenantFqdn  = '<governed>.onmicrosoft.com'
       ActivationRole      = 'Tenant Governance Administrator'
       EngineModulePath    = 'C:\path\to\AzureApiEngine\AzureApiEngine.psd1'
   }
   .\governanceRelationships\Test-GovernanceEngineFit.ps1 @params
   ```

3. Activation run: `-Activate -WhatIf` first, then `-Activate` (adds a second sign-in per tenant where the token lacks the role).
4. Read the result:

| Observation | Meaning | Decision |
|---|---|---|
| `connect` fails with a Conditional Access message | The policy blocks the system-browser flow | Stop: the engine needs a broker option (request 7), or the tenant stays on `Connect-MgGraph` |
| `consent-scopes` fails (names the scopes) | The grant is missing or the default scope does not return it | Fix the grant (3.7); if the grant exists, request 4 and explicit scopes |
| `mfa-claim` warn and `activation` fails with `MfaRule` | The sign-in token has no MFA claim | Request 3 (`-Claims`) before going on |
| `mfa-claim` pass and `activation` pass | No second MFA prompt is needed for the activation | Confirms the expectation from the daily |
| `token-silent` warn, `token-fresh` pass, `governance-api-after` 200 | The role arrives only through a new token; the second sign-in works | Go with S2 now, request 2 for S3 |
| `token-fresh` fails | Propagation delay, or the role is not shown in `wids` (group-based assignment) | Repeat after a wait; compare with the active role instance |
| `parallel-requests` pass | Two tokens coexist in one process | Confirms the single-process design |

## 8. Requests to the engine owner

1. Fix `Wait-AzureApiResult`: hand the tracker to the `RequestHandle` instead of looking it up after completion (F6, silent data loss).
2. `Connect-AzureApiEngine -ForceRefresh` (MSAL `WithForceRefresh`) so a token can be renewed after a PIM activation without a second prompt (F3).
3. `Connect-AzureApiEngine -LoginHint` is implemented locally and reports `Account`. The upstream/local module still needs `-Claims` (MSAL `WithClaims`) for MFA or authentication-context challenges; optionally a `-PassThru` can return decoded claims, never the token (F3, decision 6).
4. Store the connect token also under `https://graph.microsoft.com/.default`, or document that `-Scopes` cannot be used (F1).
5. Renew interactive tokens silently before expiry, or set the CAE client capability (F4).
6. Retry defaults: `DefaultMaxAttempts = 1` with explicit rules, or document the 30 s behavior; manifest and packaging: `PowerShellVersion = 7.6`, the `types.ps1xml` casing, the dependency DLLs in the package, `PrivateAssets=all` on the PowerShell SDK reference (F5, F10, F11).
7. Optional: a broker (WAM) option if Conditional Access requires device claims (F8).

Request 3's `-LoginHint` part is implemented in the local integration build. Force refresh, claims challenge, and request 4's default-scope compatibility remain sketched in appendix B. Minimal repro snippets for the original export are in appendix C.

## 9. Next steps for our scripts

1. The lab gate in 7.3 passed live; preserve the transcript as the architecture decision record.
2. Handshake script and README: add `-ActivationRole` (replaces the role auto-detection and the Relationship Administrator fallback), keep account choice operator-controlled without wrapper login-hint parameters, and change the prerequisite from "an admin consents per tenant" to "consent is pre-provisioned by Atruvia".
3. Port by replacing `Connect-GovernanceTenant`, `Assert-GraphContext` and `Invoke-Graph` with the engine functions of the companion script; loop instead of terminals; result list and summary from *Set-EntraDomainFederation*.
4. Build Phase 2 (request, acceptance, reconciliation) on the new base only.
5. Consent mass job (3.7) together with the engine owner.
6. Send findings F5 and F6 with the snippets of appendix C to the engine owner now; they do not depend on the lab run.

## Appendix A: patterns from Set-EntraDomainFederation

| Pattern | Where (line of the .txt) | Use in the handshake |
|---|---|---|
| Tenant input: `*`, comma list, GUID or FQDN, invalid entries skipped with a warning | `ConvertFrom-TenantInput`, 291 | Member list from `-GovernedTenantFqdn` or `governanceRelationships.json` |
| Bulk guard: a write target for several tenants requires an explicit domain filter (`.*` for all) | 1455 | Guard for template roll-out to a whole tenant group |
| Result list plus index per tenant and domain; actions `added`, `updated`, `would-add`, `would-update`, `unchanged`, `skipped`, `failed` | 50 to 95 | `invited`, `reused`, `ready`, `would-invite`, `skipped`, `failed` |
| Summary with tenant tree markers and counts, then `throw` if any failed | 97 to 200, 1547 | Same summary and exit code |
| A failure never stops the run: try/catch per tenant and per domain, `Write-Error -ErrorAction Continue` | 81 to 95, 1496 to 1515 | One failed member does not stop the others |
| `-WhatIf` passed down (`-WhatIf:$WhatIfPreference`), `ShouldProcess` before every write | 1105 to 1158, 1160 to 1242, 1288 | Role activation, invitation, request |
| Aggregated API error from all results | `Get-AzureApiResultError`, 608 | Replaces `Get-GraphFailureMessage` |
| Engine life cycle: create, start, then stop (30 s) and remove, each in its own try/catch | 1475 to 1540 | Same |
| Idempotent compare and patch with `unchanged` | `Update-DomainFederation`, 1160 | Reconciliation in Phase 2 |
| Regular expression with a timeout for user filters | `Get-DomainFilter`, 248 | Tenant or domain filters |
| Progress on the Information stream (needs `-InformationAction Continue` or `$InformationPreference`) | throughout | Our scripts use `Write-Log`; the companion script sets `$InformationPreference` |
| Not reused: catalog and service principal resolution, `CloudIdentity.Common` | 340 to 604, 1437 | Mode A only |

## Appendix B: patch sketch for requests 2, 3 and 4

Compiled in a temporary copy of the engine; not live-verified. The default interface member keeps the existing implementers (fakes, tests) compiling.

```csharp
// IMultiTenantMsalProvider.cs
public sealed record InteractiveOptions(string? LoginHint = null, bool ForceRefresh = false, string? Claims = null);

Task<TokenEntry> AcquireInteractiveAsync(string tenantId, string[] scopes, string clientId, string? redirectUri,
    InteractiveOptions options, CancellationToken ct = default)
    => AcquireInteractiveAsync(tenantId, scopes, clientId, redirectUri, ct);

// MultiTenantMsalProvider.AcquireInteractiveAsync(..., InteractiveOptions options, ...)
var account = string.IsNullOrWhiteSpace(options.LoginHint)
    ? accounts.FirstOrDefault()
    : accounts.FirstOrDefault(a => string.Equals(a.Username, options.LoginHint, StringComparison.OrdinalIgnoreCase));

if (account is not null && string.IsNullOrWhiteSpace(options.Claims))      // a claims challenge always needs the browser
{
    try { result = await app.AcquireTokenSilent(scopes, account).WithForceRefresh(options.ForceRefresh).ExecuteAsync(ct); }
    catch (MsalUiRequiredException) { result = await AcquireInteractiveCoreAsync(app, scopes, options, ct); }
}
else { result = await AcquireInteractiveCoreAsync(app, scopes, options, ct); }

// AcquireInteractiveCoreAsync: AcquireTokenInteractive(scopes).WithUseEmbeddedWebView(false),
// plus WithLoginHint(options.LoginHint) and WithClaims(options.Claims) when set

// ConnectAzureApiEngineCommand.cs
[Parameter] public string? LoginHint { get; set; }
[Parameter] public SwitchParameter ForceRefresh { get; set; }
[Parameter] public string? Claims { get; set; }

foreach (var scope in scopes.Append("https://graph.microsoft.com/.default").Distinct(StringComparer.OrdinalIgnoreCase))
    Engine.SetTokenForTenantAndScope(effectiveTenantId, scope, tokenEntry);
```

## Appendix C: repro snippets for the engine owner

```powershell
# F6: the result of a finished request is lost
$h = Add-AzureApiRequest -Engine $e -TenantId $t -Url 'https://graph.microsoft.com/v1.0/organization' -PassThru
Start-Sleep -Seconds 3
@(Wait-AzureApiResult -Handle $h).Count                   # 0
(Get-AzureApiEngineStatus -Engine $e).SuccessfulRequests  # 1

# F5: a client error is retried; measured for a 403 (30.9 s, five calls), the same code path serves 404 and 400
Measure-Command { Invoke-AzureApiRequest -Engine $e -TenantId $t -Url 'https://graph.microsoft.com/v1.0/doesNotExist' }

# F1: a token requested with -Scopes is not used
Connect-AzureApiEngine -Engine $e -TenantId $t -Scopes 'User.Read'
Invoke-AzureApiRequest -Engine $e -TenantId $t -Url 'https://graph.microsoft.com/v1.0/me'   # No token path available ...
```
