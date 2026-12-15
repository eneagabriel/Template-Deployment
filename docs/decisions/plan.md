# Implement the production handshake corrections

## Problem

The current `Invoke-GovernanceHandshake.ps1` still accepts Tenant Governance
Relationship Administrator as a fallback, writes `started` for reconciliation
readiness, disconnects the member before Phase 2, and filters onboarding mode
by managed-relationship criteria.

The AzureApiEngine and its Run-/Test-fit scripts remain evaluation material and
must stay out of the production implementation and merge.

## Production constraints

- Authentication only through `Connect-MgGraph`, `Get-MgContext`, and
  `Disconnect-MgGraph`.
- Every Graph action goes through the existing `Invoke-Graph`, which is the
  only function that calls `Invoke-MgGraphRequest`.
- No task-specific Graph cmdlets, `Invoke-RestMethod`, AzureApiEngine, or other
  HTTP transport for Graph requests.
- No backticks for line continuation; use splatted parameter hashtables and
  native PowerShell continuation.
- Child processes only for worker isolation. Runspaces and thread jobs are not
  used for authentication isolation.
- Keep the JSON status bridge; never write tokens to disk.
- Consent is pre-provisioned by Atruvia. The script only validates scopes and
  stops with a prerequisite error.
- No stage, commit, or push.
- No live Graph calls. Validate with offline Pester stubs and parser/linter.

## Proposed changes

1. Replace role fallback in `Invoke-GovernanceHandshake.ps1`.
   - TGA active.
   - TGA eligible: activate.
   - GA active, with warning that fallback was used.
   - GA eligible: activate, with warning.
   - Otherwise stop, naming account, tenant, TGA, and GA.
   - No public role parameter, no `-ActivateRole`, no Relationship
     Administrator.
   - Log the role used and whether it was active or newly activated.

2. Keep the member as a child process and test launch visibility.
   - Add a `[Parameter(DontShow)]` internal worker window-style parameter for
     controlled lab use; default is `Normal`.
   - Offline tests only verify the argument list passed to `Start-Process` for
     `Normal`, `Minimized`, and `Hidden`; they do not prove an interactive
     `Connect-MgGraph` can complete while hidden.
   - Add an offline `Start-Job` mechanics test. In PowerShell 7, `Start-Job`
     uses a child process and remains allowed; thread jobs and runspaces do not.
   - Run a manual live lab before choosing a non-visible production default.
     The test must cover WAM/browser login and, separately, device-code output.
   - Until that evidence exists, production stays visible. A hidden worker must
     never be the default for device code.

3. Extend member context lifetime and readiness.
   - Keep the JSON bridge.
   - Add `ready` status for successful reconciliation.
   - Master waits for `ready`, not `started`, in reconciliation mode.
   - Add a Master-to-Member release signal to the existing JSON bridge. Master
     writes it only after Phase 2 accepts or aborts the request.
   - The Member worker keeps the Graph context alive while waiting for request
     acceptance. No access token is written to JSON.
   - Keep `-RoleActivationDurationMinutes`; it is not a role-selection switch.
     Compute the worker hard lifetime as the shortest of:
     planned run duration,
     remaining time of the active role assignment, and
     sign-in token lifetime minus a safety margin.
     Read every active instance of the chosen role, including assignments
     inherited through groups. Use the latest valid `endDateTime` as the
     remaining role-assignment limit. This applies both to roles activated in
     the portal and roles activated by this script; the requested duration is
     only the activation request value and is not the remaining lifetime of an
     already active role.
     Warn if the tenant PIM policy caps the activation below the planned run.
   - Silent token renewal during a long worker wait is unverified and is a
     live-only test assumption.
   - Add a Master-process liveness check in the worker. The worker exits when the
     Master process ID no longer exists, even if the Master's `finally` block
     could not run.
   - The worker also has an internal hard lifetime/timeout. Master stops every
     child process from its `finally` block, including Ctrl+C, then deletes the
     bridge files. No worker can hang indefinitely.

4. Separate relationship existence from managed filtering.
   - Any active relationship determines `reconciliation` and prevents a new
     onboarding invitation.
   - Managed-template criteria are retained separately for Phase-2
     reconciliation planning.
   - Treat this as a live-test assumption: add tests and record how
     `addOnTenant`, `default`, and `terminationRequestedByGoverningTenant`
     affect the invitation decision.

5. Align errors and README with consent/sign-in decisions.
   - Missing pre-provisioned scope: prerequisite error naming tenant, account,
     and missing scope.
   - Document the stale-token paths:
     roles pre-activated in portal before the first token, one automatic
     WAM-off browser attempt whenever a token predates the active role, explicit
     device code where CA allows it, and an approved own client/engine decision.
   - Whenever a token's issue time is earlier than the active role's start time
     (regardless of who activated the role), disconnect and attempt exactly one
     browser sign-in with WAM temporarily disabled when the installed
     `Set-MgGraphOption` exposes a supported parameter. Verify effectiveness
     from the new token's tenant/account/scopes and `wids`; never infer success
     from the option alone. Restore the persisted original option in `finally`.
     Log `DisableLoginByWAM` before `Connect-MgGraph`, and `ContextScope`,
     `AuthType`, `TokenCredentialType`, and token issue time after it.
     Device code is explicit and never the default.
   - A plain rerun is not a recovery path: WAM can return the same roughly
     24-hour token that predates the role.
   - Write `fresh-token-required` to `member-status.json` and persist it before
     the worker exits if no role-bearing token is obtained. Master reports
     `FreshTokenRequired` distinctly and continues with the next Member. If a
     worker exits without any valid terminal status, Master reports "worker
     ended without status" and continues with the next Member.
   - State sign-in counts precisely. `N+1` applies only when every role is
     already active before the first token is issued and the token is usable.
     Each in-script activation requires one additional broker-free sign-in in
     that tenant; failure stops with `fresh-token-required`.
   - Document the engine as pending Lennart's written Rule-1 approval.
     Keep the README note to at most two lines; put the approval request and
     decision context in the draft merge-request description.
   - Do not add consent handling or device code as a new default.

6. Add offline Pester coverage.
   - Role resolution for Master and Member:
     TGA active,
     TGA eligible,
     GA active only,
     TGA eligible with GA active (TGA is activated; GA is not used),
     both active (TGA used; no activation),
     both eligible (TGA activated),
     GA eligible only,
     neither,
     and GA activation pending approval.
   - `ready` status and master wait behavior for reconciliation.
   - `fresh-token-required` status is reported distinctly and does not stop the
     remaining Member batch.
   - WAM-off browser success and ineffective renewal both when the role is
     newly activated and when the role is already active, a different account
     on the renewed sign-in, sign-in option/context/token-issue logging, and
     restoration of the original WAM setting after an error.
   - A worker exit without a terminal status produces
     "worker ended without status" and does not stop the remaining batch.
   - Active-but-unmanaged relationship does not trigger onboarding.
   - Worker argument/window-style behavior for Normal, Minimized, Hidden,
     and the offline `Start-Job` mechanics.
   - Release signal, hard-lifetime calculation, Ctrl+C/finally process
     cleanup, and bridge deletion. Test:
     latest `endDateTime` across two active assignments, including a
     group-inherited assignment;
     portal-activated remaining role time;
     script-activated remaining role time;
     token-lifetime margin;
     worker exit when the Master process ID no longer exists;
     `fresh-token-required` persisted before exit; and
     worker exit without a terminal status.
   - Token values never appear in JSON files.
   - Existing Phase-1 invitation paths remain unchanged.
   - Pester 5.7.1 is installed locally, so no package installation is needed.
     The `Invoke-GovernanceHandshake.Tests.ps1` file is kept untracked/session
     local until Lennart confirms that tests belong in CID-2606. Before
     creating either local file, add these exact entries to `.git/info/exclude`
     and do not edit `.gitignore`:

     ```text
     /governanceRelationships/Invoke-GovernanceHandshake.Tests.ps1
     /governanceRelationships/notes-lab.md
     ```

     Then create `Invoke-GovernanceHandshake.Tests.ps1` and `notes-lab.md`, and
     verify both files with `git check-ignore -v <file>`. Remove the entries
     when Lennart approves committing tests.

7. Shorten the production README.
   - Add quick start, expected per-member output, Graph invitation validation,
     and at most eight troubleshooting rows.
   - Keep concise tested and not-tested lists.
   - Move dated lab timestamps/offline-check counts to an uncommitted
     `notes-lab.md`; no evaluation Run-/Test-GovernanceEngineFit commands in
     the operator guide.
   - The same notes file contains the draft merge-request description:
     AzureApiEngine is awaiting Lennart's written Rule-1 approval, while the
     production implementation remains `Connect-MgGraph` +
     `Invoke-MgGraphRequest`.

## Files

- `governanceRelationships\Invoke-GovernanceHandshake.ps1`
- `governanceRelationships\README.md`
- `governanceRelationships\Invoke-GovernanceHandshake.Tests.ps1`
  (session-local/untracked pending Lennart's decision)
- `governanceRelationships\notes-lab.md` (local/untracked)
- No changes to the AzureApiEngine Run-/Test-fit files as production code.

## Validation

- PowerShell parser for the handshake and tests.
- PSScriptAnalyzer if available.
- Pester offline suite; no network and no live Graph.
- Search verification:
  - `Invoke-MgGraphRequest` remains the only Graph transport.
  - no continuation backticks in changed PowerShell.
  - no `Tenant Governance Relationship Administrator`.
  - no public `-ActivateRole` or `-RoleName` parameter.
  - no access token literal in JSON artifacts.
- Report diff, tests, parser, and every remaining live-only assumption.
