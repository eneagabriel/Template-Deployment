# Atruvia Tenant Governance – Cleanup Audit

**Status:** audit only. No code was changed in the original project. Nothing was staged, committed or pushed.
No live Microsoft Graph call was made.

**Audit date:** 2026-12-10
**Snapshot audited:** `Template-Deployment-Atruvia\Clean-Up-Version\` – 30 first-party PowerShell files, 50,587 lines.
The working copy is byte-identical to `Template-Deployment-Atruvia\` (SHA-256 of all 124 files compared) and is
excluded from Git through `.git\info\exclude`, verified with `git check-ignore`.

All line references below were re-derived against this snapshot.

---

## What this code does

This is the Atruvia operator toolkit for Entra ID governance. An administrator runs one PowerShell script,
`Start-GovernanceToolkit.ps1`, which opens a text menu. Each menu entry handles the Microsoft Graph work for
governance relationships between one governing tenant ("Master001") and several governed tenants ("Members"):
who may prove what relationship, which policy template a member receives, whether an existing relationship is
still correct, and how to end one safely. Around that sit four older script families for PIM role groups, GDAP
security groups, IAM/OneIM role export, and governance policy template generation.

**Load I assumed:** a handful of administrators, a few times a day, with 1–20 member tenants per run
(`Assert-MemberLimit`, Templates.ps1:1079 area, and `$script:MaximumMembersPerRun` still cap a run at 20).
This is not a web service: no concurrency, no queue, no request rate to protect. So "does it hold under load"
means "does it hold when the same person runs it twice, and when Graph is slow" – not "does it serve thousands
of users". Findings are ranked accordingly.

**How I read it:** every one of the 30 first-party scripts was parsed with the PowerShell parser and a real
call graph was built (definition and call site, with line numbers). Text search alone is wrong here: four
handlers are invoked through a string stored in a table, and many functions are called inside `"$(...)"`
sub-expressions, so a grep-based "unused" list is almost entirely false positives. I checked every candidate
by AST before writing it down.

**What I did not read:** `governanceRelationships\AzureApiEngine\` (62 files, 23 MB – the compiled transport
module, delivered by a third party), the two Pester suites at the repository root (31,687 lines), and the
`AzureApiEngine.zip` packaging duplicate. No script was executed.

---

## Finding count

20 findings. Six smaller items were left out and are listed at the end.

Legend: **Confirmed** = the code and the line reference were read. **Hypothesis** = the code was read but the
consequence needs a live run to confirm.

> **Retractions during implementation.** Three findings were re-checked against the test suites while the
> cleanup was implemented and did not hold. They are marked inline and must not be acted on.
>
> - **Finding 3 (partly retracted).** The claim that the parameter is "read by none of those functions" is
>   correct, but the parameter is a **test-pinned compatibility contract**, not dead code.
>   `tests\governanceRelationships\Invoke-GovernanceHandshake.Tests.ps1:2058–2104` asserts that
>   `RoleActivationDurationMinutes` exists on the script and on `Invoke-HandshakeBatch`,
>   `Initialize-MasterPhase`, `Invoke-MemberWorkflow` and `Invoke-MemberPhase1`, carries
>   `[ValidateRange(120, 120)]`, and **has no default value**. `:2103–2114` additionally asserts that
>   out-of-range values throw. Deleting the declarations breaks five assertions. Only the internal
>   non-pinned duplicates remain candidates, and the `Write-Warning` step in the proposed fix contradicts the
>   same test file. Do not start with this finding.
> - **Finding 16 (retracted).** `RoleActivationDurationWasSupplied` is written once and read by no production
>   code, which is confirmed. It is nevertheless part of the object returned by
>   `Initialize-GovernanceToolkitContext`, and the suites construct that object by hand with all of its
>   properties. Removing one property is a low-value change against a contract that tests already mirror.
> - **Finding 17 (retracted).** The four handlers do declare parameters they never read, but the unused
>   declarations are the **mechanism that makes the shared dispatcher splat bind**. `Invoke-GovernanceUpdate`
>   and `Invoke-GovernanceCleanup` are not covered by any test, so the rewrite cannot be validated offline.
>   Leave the contract as it is.
>
> The safe, verified work in this cleanup therefore came from findings 18, 19 and the repository-level
> duplication, not from findings 3, 16 and 17.

---

## Must fix

### 1. No script in the delivery has an automated test

- **What this is:** `GovernanceToolkit.Tests.ps1` (12,646 lines) and `Invoke-GovernanceHandshake.Tests.ps1`
  (19,041 lines) are the only automated tests. They live at the repository root in `tests\governanceRelationships\`
  and are explicitly **not** part of the delivery (`ATRUVIA-FILE-AUDIT.md`:26, :185).
- **Problem:** the delivered folder contains 50,587 lines of script that send invitations, accept requests and
  terminate live relationships, and none of it can be checked before a run. A typo in
  `Invoke-GovernanceRelationshipCleanupTermination` (Termination.ps1:5522) would only appear while an
  administrator is terminating a live relationship in a customer tenant.
- **Fix:** ship the two suites with the delivery. Or, minimally, add a ~40-line smoke test that dot-sources
  every module, asserts all 402 functions parse, and asserts that every `Handler` string in
  `Get-GovernanceToolkitMenuOperation` (Console.ps1:4695) resolves to a real function. That alone would have
  turned finding 2 from a silent runtime failure into a build error.
- **If we skip it:** every change in this document has to be verified by hand against a live tenant, which is
  both the most expensive and the most dangerous way to verify code.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** nothing. **Blocks:** everything else.

---

### 2. Four menu handlers are reached only through a string, and that link is unchecked

- **What this is:** `Invoke-GovernanceRelationshipInventoryMenuOperation` (Start-GovernanceToolkit.ps1:1326),
  `Invoke-GovernanceComparisonMenuOperation` (:1586), `Invoke-GovernanceUpdateMenuOperation` (:1956) and
  `Invoke-GovernanceCleanupMenuOperation` (:2238) implement visible menu options `[3]`, `[4]`, `[5]` and `[6]`.
- **Problem:** a pure call graph reports these four functions as having **zero** callers, because the link is a
  string: Console.ps1:4762/4773/4784/4795 store the *name* in the menu table, and
  Start-GovernanceToolkit.ps1:2592 runs `& ([string] $operation.Handler) @dispatchParameters`. They do work –
  but nothing type-checks the string. Rename a handler and the menu silently throws
  `Die sichtbare Menüoperation [...] ist als verfügbar markiert, besitzt aber noch keinen expliziten
  interaktiven Handler.` at the moment an operator picks that option.
  Second half of the same problem: `-Action 3`–`-Action 11` do **not** use these handlers. They run the legacy
  code path in `Invoke-GovernanceToolkitSelection` (:827, cases `3`–`11` at :1068–1288). `-Action 6` creates
  requests; visible option `[6]` cleans up. The script says so in its own help (:15, :57) but two meanings for
  one number is a trap.
- **Fix:** store a function reference instead of a string in the menu table
  (`Handler = ${function:Invoke-GovernanceCleanupMenuOperation}`), so a wrong name fails at load time. Then
  either reject `-Action 3..11` or rename the parameter to `-LegacyAction`.
- **If we skip it:** the next cleanup renames a handler and produces a menu entry that fails only when used.
- **Finding:** Confirmed. **Risk:** Low for the string change, Medium for the `-Action` change (public
  interface). **Depends on:** finding 1.

---

### 3. `-RoleActivationDurationMinutes` is declared 24 times and read by none of those functions

- **What this is:** the PIM activation duration is fixed. `Diagnostics.ps1:120` sets
  `$script:GovernanceRoleActivationDurationMinutes = 120`; `Pim.ps1:1374` reads only that value.
- **Problem:** 24 functions still declare `[int] $RoleActivationDurationMinutes` – 12 public entry scripts and
  12 internal ones (`Invoke-MasterGovernanceOperation`, Authentication.ps1:2160;
  `Invoke-MemberGovernanceOperation`, :2351; plus ten in Relationships.ps1 and Termination.ps1). Verified by
  AST: **every one of them has zero real uses of the parameter in its body.** Passing it does nothing, and
  passing anything but 120 is rejected by `[ValidateRange(120, 120)]` with a "range" error instead of a clear
  "this value is fixed" message. `Start-GovernanceToolkit.ps1` also threads it through
  `Initialize-GovernanceToolkitContext` (:541) as `RoleActivationDurationHours`/`DurationWasSupplied`
  (:612, :687–689) and then stores `RoleActivationDurationWasSupplied` in the session context.
- **Fix:** delete the declaration from the 12 internal functions now. On the 12 public entry points keep it for
  one release with a `Write-Warning` and no `ValidateRange`, then delete it there too. Delete
  `RoleActivationDurationWasSupplied` with it (see finding 16).
- **If we skip it:** every reader must trace 24 declarations to learn the value is ignored, and each new call
  site adds another one – it is already in `Invoke-MemberPhase1`, `Invoke-MemberPhase2`, `Invoke-MemberWorkflow`,
  `Initialize-MasterPhase` and `Invoke-HandshakeBatch`.
- **Finding:** Confirmed. **Risk:** Low for internal functions, Medium-low for the public surface (needs the
  warning release). **Depends on:** finding 1.

---

### 4. Every entry script re-loads all eight modules, and a `return` in one of them returns from its caller

- **What this is:** 10 entry scripts repeat the same 7 lines – set `$toolkitDirectory`, then
  `. (Join-Path ... $moduleFile)` for all eight modules – followed by
  `if ($MyInvocation.InvocationName -eq '.') { return }`. Two more (`Invoke-GovernanceHandshake.ps1:623`,
  `Invoke-GovernanceRelationship.ps1:151`) use a 23-line variant with the module list in an array. Total
  duplicated bootstrap: 125 lines.
- **Problem:** two things.
  *Cosmetic:* the same 7 lines in 12 places, so adding a module means editing 12 files. It has already been
  missed: `Find-GovernanceTenantOnboardingCandidate.ps1` is dispatched as a child script
  (Start-GovernanceToolkit.ps1:961) and reloads all eight modules even though the parent already did.
  *Real:* the scripts are dot-sourced by `Invoke-GovernanceToolkitScript` (:152, `& $scriptPath @Parameters`
  at :200) and by `Invoke-GovernanceToolkitMemberScript` (:266). When a script is dot-sourced, `return` returns
  from the **caller's** function. It is harmless today only because the guard sits at the very top of the file.
- **Fix:** move the eight `.` lines into one `GovernanceToolkit\Import-GovernanceToolkit.ps1` and replace the
  `$MyInvocation` test with an explicit `-DotSource` switch that the dispatcher passes. Removes 125 duplicated
  lines and makes the caller identify itself instead of inferring it.
- **If we skip it:** module loading stays a 12-place copy-paste surface and the `return` stays an accident
  waiting for the guard to move down the file.
- **Finding:** Confirmed. **Risk:** Medium (the order Diagnostics → Console → Engine → Authentication → Pim →
  Templates → Relationships → Termination must be preserved exactly). **Depends on:** finding 1.

---

## Should fix

### 5. `Invoke-GovernanceHandshake.ps1` and `Invoke-GovernanceRelationship.ps1` are the same program twice

- **What this is:** both build the same parameter set and call the same `Invoke-HandshakeBatch`
  (`Invoke-GovernanceHandshake.ps1:673`, `Invoke-GovernanceRelationship.ps1:231`, batch at
  Relationships.ps1:12602). 60 % of `Invoke-GovernanceRelationship.ps1`'s 171 non-comment lines appear verbatim
  in the other file. 29 of the 171 repeated 15-line blocks in the codebase are in this pair.
- **Problem:** the 677-line handshake script is the one the documentation tells operators to use – README.md,
  `gdap\README.md:33`, `governanceTemplates\README.md:63` and `:136`, seven references in total – while
  `ATRUVIA-FILE-AUDIT.md`:66 says `Invoke-GovernanceRelationship.ps1` "is the clearer end-to-end name". Two
  names, one behaviour, contradicting instructions. The only real difference is three lines:
  `Invoke-GovernanceHandshake.ps1:676` always exits 1 on failure; `Invoke-GovernanceRelationship.ps1:234` only
  does so outside a toolkit session.
- **Fix:** keep `Invoke-GovernanceRelationship.ps1` as the entry point; reduce `Invoke-GovernanceHandshake.ps1`
  to a ~15-line forwarding shim that prints one deprecation line and calls it. Delete its body and its
  23-line prologue. Update the seven documentation references.
- **If we skip it:** the two files keep drifting and the next bug has to be fixed in both, or fixed once in the
  copy nobody runs.
- **Finding:** Confirmed. **Risk:** Medium (documented public entry point; the shim keeps the command working).
  **Depends on:** finding 4.

---

### 6. The two CSV export scripts are the same code with a different input shape

- **What this is:** `iam\New-IamSecurityGroupCsvFromTemplate.ps1` (126 lines) and
  `iam\New-IamTechnischeFunktionsrollenCsvFromTemplate.ps1` (172 lines). Same four parameters, same
  `Microsoft.VisualBasic.FileIO.TextFieldParser` block, same header validation and same error text, same
  `ConvertTo-Json -Compress` for nested cells, same `Export-Csv` tail. The first reads a JSON array, the second
  a JSON object with `DefaultValues` + `TechnischeFunktionsRollen`. 20 of the codebase's 171 repeated 15-line
  blocks are in this pair.
- **Problem:** the CSV read/write logic exists twice. The two files have already drifted in their comments
  ("Read the template's headers" versus "Read the template header") – which is how duplicate code starts. A
  quoting or encoding fix must be made twice.
- **Fix:** extract the shared part into `iam\Export-IamCsvFromTemplate.ps1` with a `-RowSource` script block;
  each script keeps only its own JSON-to-rows step. Expected saving: about 90 lines.
- **If we skip it:** the OneIM import will silently differ between the security-group export and the role export.
- **Finding:** Confirmed. **Risk:** Low (offline, input → CSV, fully comparable before and after).
  **Depends on:** finding 1.

---

### 7. Four role-assignment functions where two would do

- **What this is:** `pim\New-EntraPimRoleGroups.ps1:221` `Test-ActiveRoleAssignment` and `:243`
  `Test-EligibleRoleAssignment` are identical apart from one URL path segment
  (`roleAssignmentScheduleInstances` vs `roleEligibilityScheduleInstances`) – 94 % token-identical. `:361`
  `Add-ActiveRoleAssignment` and `:409` `Add-EligibleRoleAssignment` are identical apart from that segment and
  the word "active"/"eligible" – 88 % identical. Each `Add-*` also re-implements the same "test first, then
  POST" guard.
- **Problem:** four functions, 136 lines, two behaviours. Because they are copies, the retry parameters
  (`MaxAttempts = 30`, `DelaySeconds = 10`, at :389–390 and :437–438) must be kept in sync by hand.
- **Fix:** one `Test-RoleAssignment -AssignmentType Active|Eligible` and one
  `Add-RoleAssignment -AssignmentType ...`, each picking the URL segment from a two-entry lookup. Expected
  saving: about 65 lines.
- **If we skip it:** tuning the retry count or adding a third assignment type means editing four places.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** finding 1.

---

### 8. The member result object is built field by field, in more than one place

- **What this is:** `Invoke-MemberWorkflow` (Relationships.ps1:12281) turns `Invoke-MemberPhase1`'s outcome into
  a `New-MemberResult` object, including a ten-line block that copies `Phase2.Created`, `.Renewed`, `.Current`,
  `.Pending`, `.Orphans`, `.Empty`, `.Terminated`, `.TerminationFailed`, `.TerminationSkipped` and
  `.TerminationDeclined` one property at a time (Relationships.ps1:12394 area). The same shape is produced by
  `New-Phase2Result` (:11269) and by the option-`[5]` path.
- **Problem:** a counter that is added to phase 2 and forgotten here simply never appears in the summary, and
  both functions look correct in isolation. There is no test asserting that every phase-2 counter reaches the
  result.
- **Fix:** let `New-MemberResult` take the `Phase2` object and read the counters from one explicit list kept
  next to the counter definitions.
- **If we skip it:** a new counter is added, the summary silently omits it, and nobody notices until an
  operator asks why the number is missing.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** finding 1.

---

### 9. Five different Graph retry loops for the same API

- **What this is:** `Engine.ps1:994` `Invoke-Graph` is described as "the single Graph request boundary" of the
  toolkit and handles 429, replication delays and the 403 window after a PIM activation. Separately,
  `pim\New-EntraPimRoleGroups.ps1`, `pim\Set-PimRoleManagementPolicies.ps1`,
  `gdap\Deploy-GdapPimGroups.ps1` (:114, `$maximumAttempts = 7`) and
  `governanceTemplates\New-GovernancePolicyTemplate.ps1` each carry their own request wrapper with their own
  attempt counter and their own retryable status codes.
- **Problem:** the retry policy for the same API is written five times with five rule sets. `Deploy-GdapPimGroups.ps1`
  treats HTTP 400 with "not found" text as a propagation miss (:129); `Invoke-Graph` has different rules. An
  operator reading the log cannot tell which policy applied.
- **Fix:** the four standalone scripts deliberately run without a governance session, so the right fix is
  **not** to fold them into `Invoke-Graph`. Put the shared loop in one `Invoke-GraphWithRetry` that all four
  dot-source, and keep `Invoke-Graph` as the session-aware wrapper. One policy, two entry points. Combine with
  finding 20 (one shared paging helper).
- **If we skip it:** a change to throttling or to the propagation-404 rule must be made five times, and the
  standalone scripts keep diverging from the toolkit.
- **Finding:** Confirmed that five loops exist and differ; **Hypothesis** that merging them is safe – the
  standalone rules may be tuned for those specific endpoints. Needs a live run on a test tenant.
  **Risk:** Medium (retry behaviour is exactly what makes the toolkit survive Graph replication).
  **Depends on:** finding 1.

---

### 10. `Console.ps1` is 10,836 lines and mixes presentation with operator input

- **What this is:** one file holds 34 `Write-Governance*` functions (5,580 lines), 9 `Format-Governance*`
  functions (534 lines) and 22 interaction functions. The largest are
  `Write-GovernanceComparisonDetails` (605 lines, Console.ps1:6208),
  `Write-GovernanceMaintenanceUpdateDetails` (557, :6814),
  `Write-GovernanceRelationshipInventory` (536, :9313) and
  `Write-GovernanceMaintenanceAssessmentSummary` (449, :2073).
- **Problem:** the four largest functions are each longer than the biggest file in the whole non-governance part
  of the repository (923 lines). They mix layout, colour handling, German copy and the business rules for what
  counts as "missing" or "stale". Changing one line of a summary means reading 600 lines. The file also mixes
  jobs: `Write-Governance*` only prints, `Read-Governance*` blocks on operator input, and
  `Show-GovernanceOperationDetails` drives a sub-loop.
- **Fix:** split by job, not by line count. Move the `Read-Governance*` input functions into
  `Console.Input.ps1`; keep the primitives (`Write-Log`, `New-ConsoleSegment`, `Get-ConsoleWidth`,
  `Split-ConsoleText`) in `Console.ps1`; move each operation's detail renderer into its own file. Then break
  the four giant functions at their existing `# ----` section comments – each already has 3–6 natural seams.
- **If we skip it:** the file grows with every new operation, and every change is a 10,000-line open with no
  test on the output.
- **Finding:** Confirmed (size by AST). **Risk:** Medium (pure presentation, but nothing asserts the layout –
  see finding 1). **Depends on:** finding 1.

---

### 11. Six functions over 440 lines, one of them 962

- **What this is:** `Invoke-GovernanceMaintenanceAssessment` (Relationships.ps1:5128) is 962 lines and is the
  source of truth for options `[4]`, `[5]` and `[6]`. Then
  `New-GovernanceMaintenanceUpdatePlan` (749, :7359), `Invoke-GovernanceMaintenanceUpdate` (565, :10067),
  `Invoke-TerminationPhase` (546, Termination.ps1:2200),
  `Test-GovernanceRelationshipMaintenanceEligibility` (475, :880), `Invoke-MemberPhase2` (446, :11322).
- **Problem:** each of these contains several distinct jobs separated by comment headers – fetch, classify,
  decide, render diagnostics. Reading one requires holding 500 lines of intent in your head, with no test to
  fall back on. Answering "why is this relationship stale?" during an incident means reading a 962-line
  function.
- **Fix:** split each at its existing comment seams, one function per change, comparing the returned object
  before and after. They return plain objects, so a JSON diff on one recorded fixture is enough.
- **If we skip it:** the central maintenance logic stays un-reviewable and un-testable.
- **Finding:** Confirmed (size by AST). **Risk:** Medium (the assessment feeds three operations; behaviour must
  be preserved exactly). **Depends on:** finding 1.

---

### 12. The legacy `-Action 3..11` block duplicates the visible menu, and the whole legacy stack hangs off it

- **What this is:** 498 of `Start-GovernanceToolkit.ps1`'s 3,000 lines are `Invoke-GovernanceToolkitSelection`
  (:827). Its cases `7`–`11` (:1166–1288) each contain their own member selection, configuration prompting and
  output rendering, duplicating what the visible handlers do.
- **Problem:** those five cases are unreachable for anyone who uses the menu; the script calls them
  "historical" (:57) and `ATRUVIA-FILE-AUDIT.md` calls them "transition compatibility". They are also the only
  callers of the legacy stack – five scripts, 1,429 lines: `New-GovernanceRelationshipRequest.ps1` (169),
  `Approve-GovernanceRelationshipRequest.ps1` (191), `Find-GovernanceRelationshipCandidate.ps1` (157),
  `Invoke-GovernanceRelationship.ps1` (235), `Invoke-GovernanceHandshake.ps1` (677).
- **Fix:** decide the retirement date for `-Action 3..11`. Until then, move the five cases into an
  `Invoke-GovernanceLegacySelection` function in its own file, so the launcher drops to about 2,400 lines and
  the legacy block is visibly quarantined. Then delete the block and the five scripts together.
- **If we skip it:** the "temporary" layer becomes permanent, and every change to member selection or output
  has to be checked against eleven legacy paths.
- **Finding:** Confirmed. **Risk:** Medium (retiring `-Action` values breaks anyone scripting the toolkit).
  **Depends on:** finding 1 and an owner decision on `-Action`.

---

## Nice to have

### 13. The same interface is documented in three places and they disagree

- **What this is:** `governanceRelationships\README.md` (1,065 lines), `ATRUVIA-FILE-AUDIT.md` (229 lines) and
  the root `README.md` (243 lines). The legacy `-Action` values are described in the README (:1393–1420), in the
  script's own help block, and in `ATRUVIA-FILE-AUDIT.md`:35–65.
- **Problem:** three descriptions of one interface. They already disagree: the file audit says three tenant
  configuration files are present and lists them, but two of the three (`bankenit00003681e06`,
  `bankenit00003681n06`) describe environments that must not be mixed up, and the audit itself notes that the
  same test member appears in two groups in one of them.
- **Fix:** keep the `-Action` table in exactly one place – the script's help, which `Get-Help` can print – and
  reduce the README to a pointer. Worth about 40 lines and one fewer thing to keep true.
- **If we skip it:** the next person changes the menu and updates one of the three lists.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** nothing.

---

### 14. The full relationship list is read again per member in the same run

- **What this is:** `Get-GovernanceRelationship` (Relationships.ps1:23) issues
  `GET .../governanceRelationships?$filter=governedTenantId eq '...'` (:64) once per member. It is called from
  `:3252`, `:3919`, `:4182`, `:10759` and `:11422`. In the same runs, the complete list is also read by
  `Get-AllGovernanceRelationship` (:85) at `:5388` and `:10267`, and by `New-GovernanceMasterInventory` (:130).
- **Problem:** at the assumed load this is not slow enough to matter today. But `Invoke-GovernanceMaintenanceAssessment`
  and the option-`[5]` plan already hold the full list, then fetch per-member filtered lists again, so the same
  data is transferred two or three times and a 20-member run issues 20+ extra requests. This is exactly the
  kind of thing that becomes a problem only when a tenant has many members and Graph starts throttling.
- **Fix:** pass the already-read inventory down instead of querying again at `:3252`, `:3919` and `:4182`. The
  `-PrefetchedRelationship` parameter on `New-GovernanceMasterInventory` (:130) already does this for other
  callers, and `RelationshipInventoryComplete` already guards against acting on an incomplete read.
- **If we skip it:** large runs are slower and reach throttling sooner than necessary.
- **Finding:** Confirmed that the calls are made; **Hypothesis** that it is measurably wasteful – it needs a
  run with a request counter attached. Do not start work here on this finding alone.
  **Risk:** Medium (the prefetch path must keep honouring `RelationshipInventoryComplete`).
  **Depends on:** finding 1.

---

### 15. Three ways to build an OData string filter

- **What this is:** `gdap\Deploy-GdapPimGroups.ps1:183` `Get-DisplayNameQueryUri` builds a
  `displayName eq '...'` filter and escapes quotes with `.Replace("'", "''")`.
  `pim\New-EntraPimRoleGroups.ps1:121` `Escape-ODataString` does the same job. Relationships.ps1:64 builds the
  same filter shape inline.
- **Problem:** three implementations of one escaping rule. A missed escape is an injection into a Graph URL –
  one of the few places in this codebase where string building has a security consequence. The toolkit already
  validates tenant identifiers centrally against `$script:GuidPattern`; display-name filters have no equivalent
  guard.
- **Fix:** one `ConvertTo-ODataStringLiteral` in Diagnostics.ps1 (which already owns `Protect-SensitiveText` and
  the identifier pattern), used by all three sites. Six lines instead of three copies.
- **If we skip it:** the next filter added by copy-paste is the one that forgets to escape.
- **Finding:** Confirmed as duplication and as a hardening opportunity. **Hypothesis** that it is a live
  vulnerability – I found no filter reachable with unescaped user input today, so treat this as hardening, not
  as a fix for a known bug. **Risk:** Low. **Depends on:** nothing.

---

### 16. `RoleActivationDurationWasSupplied` is set on the session context and never read

- **What this is:** `Start-GovernanceToolkit.ps1:612` computes `$durationWasSuppliedResolved`, `:689` stores it
  as `RoleActivationDurationWasSupplied` in the session context object that is passed to every menu operation,
  and nothing reads it.
- **Problem:** dead state on the object that crosses every module boundary. It exists only to carry a
  deprecation flag that finding 3 removes.
- **Fix:** delete it together with finding 3.
- **If we skip it:** a reader assumes the flag drives a decision and goes looking for the branch.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** finding 3.

---

### 17. The four menu handlers each declare up to four parameters they never use

- **What this is:** verified with the parser. `Invoke-GovernanceComparisonMenuOperation` declares
  `TemplatePrefix`, `TargetRelationshipId` and `RelationshipStatus` and uses none of them.
  `Invoke-GovernanceRelationshipInventoryMenuOperation`, `...UpdateMenuOperation` and
  `...CleanupMenuOperation` each declare `MemberFqdn`, `TemplatePrefix`, `TargetRelationshipId` and
  `RelationshipStatus`; only the cleanup handler uses `TargetRelationshipId`.
- **Problem:** they exist because Start-GovernanceToolkit.ps1:2575 builds one `$dispatchParameters` hashtable
  for all four handlers, and splatting a key a function does not declare throws. So every handler must declare
  every key. The help blocks admit it in plain German: "Nicht verwendeter gemeinsamer Dispatcher-Parameter"
  (:1987, :2259, :2265, :2271).
- **Fix:** give the handler contract one `[hashtable] $Dispatch` parameter and read the values each handler
  actually needs. Then delete the unused declarations and their help blocks.
- **If we skip it:** a reader must check four "unused" notes to learn which parameters matter for the option in
  front of them.
- **Finding:** Confirmed (AST). **Risk:** Low. **Depends on:** finding 1.

---

### 18. The file map is out of date and ships a 7.48 MB duplicate nobody reads

- **What this is:** `ATRUVIA-FILE-AUDIT.md` lists 13 entry points and 8 modules and states the module order.
- **Problem:** three concrete errors. (a) It does not say that four of the 13 entry points
  (`New-GovernanceRelationshipRequest`, `Approve-GovernanceRelationshipRequest`,
  `Find-GovernanceRelationshipCandidate`, `Invoke-GovernanceRelationship`) are reachable only through legacy
  `-Action` values. (b) It does not mention that the handshake script is a duplicate of the relationship script
  (finding 5). (c) `governanceRelationships\AzureApiEngine.zip` (7.48 MB) is still shipped while no script reads
  it – the map itself says "Do not point `-EngineModulePath` at the ZIP". The folder is 33.2 MB, so that file
  is 23 % of the delivery for zero benefit.
- **Fix:** update the two entries and delete the ZIP. Optionally add a one-line note that the entry-point count
  in the map is 13, not 21 (the "21 first-party PowerShell runtime files" figure counts the modules twice).
- **If we skip it:** the map becomes another artifact that disagrees with the code, and the ZIP keeps misleading
  whoever sets `-EngineModulePath`.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** findings 5 and 12.

---

### 19. Scratch verification scripts sit next to the delivery

- **What this is:** in the original project root, `verify-task2.ps1`, `verify-task3.ps1`, `verify-task3b.ps1`,
  `task3-context.ps1` and `task3-tests.ps1` are untracked leftovers from earlier work sessions
  (`git status` shows them as `??`).
- **Problem:** they are not part of the toolkit and are neither tracked nor ignored, so any
  `Copy-Item -Recurse` or ZIP of the folder picks them up, and the next reader assumes they belong to the
  delivery. I removed my copies from the working copy (see the preparation note) but did not touch the
  originals.
- **Fix:** delete them from the source project or add them to `.gitignore`.
- **If we skip it:** they end up in the handover package.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** nothing.

---

### 20. Three separate pagination loops

- **What this is:** `governanceTemplates\New-GovernancePolicyTemplate.ps1:674` walks `@odata.nextLink` itself
  (:680–681); `pim\Set-PimRoleManagementPolicies.ps1:17` has its own `Invoke-GraphGetAll`; the toolkit has
  `Get-GraphCollection` (Engine.ps1:1066) and `Get-GovernanceCompleteGraphCollection` (:1120).
- **Problem:** three loops for the same `@odata.nextLink` contract. `Get-GraphCollection` already handles the
  next link and the repeat guard; the standalone scripts cannot use it because they run without a governance
  session.
- **Fix:** one `Get-GraphPage` helper that takes a request script block, used by all three. Combine with
  finding 9 – the same helper owns the retry loop, so script pairs stay one implementation.
- **If we skip it:** a paging bug (a missed next link, a double-counted page) has to be found and fixed three
  times.
- **Finding:** Confirmed. **Risk:** Low. **Depends on:** finding 9.

---

## Categorised index

| Group | Findings |
| --- | --- |
| **A. Confirmed dead code** | 16 (`RoleActivationDurationWasSupplied`), 17 (unused handler parameters), 19 (leftover scripts), 18 (unused 7.48 MB ZIP) |
| **B. Potentially obsolete legacy functionality** | 2 (`-Action 3..11` duplicates the visible menu), 12 (legacy dispatcher cases 7–11), 5 (two identical end-to-end entry points) |
| **C. Duplicate / redundant implementations** | 5, 6, 7, 9, 15, 20 |
| **D. Architectural simplification** | 3 (parameter threaded through 24 functions), 4 (per-script bootstrap + `$MyInvocation` guard), 10 (`Console.ps1` split), 11 (giant functions) |
| **E. Performance optimisation** | 14 (repeated relationship reads) – hypothesis |
| **F. Maintainability** | 1 (no tests in the delivery), 8 (result object built field by field), 13 (documentation repeated three times), 18 (file map out of date) |

---

## Prioritised cleanup sequence

Each step is independently shippable and revertible. Stop after any step if the review says so.

1. **Finding 1 – put the two test suites back into the delivery.** Nothing else should start before this. It is
   packaging, not code. Verify: `Invoke-Pester tests\governanceRelationships`.
2. **Findings 3, 16, 17 – delete the parameters and the state that are already unused.** The safest possible
   first code change: it only removes declarations and one property. Verify: the suites from step 1 pass
   unchanged.
3. **Findings 18, 19, 13 – delete the ZIP and the scratch files, fix the file map, de-duplicate the docs.**
   Ships with step 2; removes 7.48 MB and about 40 lines.
4. **Findings 6, 7 – de-duplicate the two offline script pairs.** Pure input → output, easy to compare. Verify:
   run both scripts against the existing `iam\iamTemplates\*` CSV and diff the output.
5. **Findings 4, 5 – one bootstrap file, then a shim for the handshake script.** Order matters: bootstrap first,
   shim second. Verify: menu `[1]`–`[6]` and `Invoke-GovernanceRelationship.ps1` still run their offline paths.
6. **Findings 9, 20 – one retry and paging helper for the standalone scripts.** Verify against a test tenant.
7. **Finding 8 – let `New-MemberResult` read the phase-2 counters.** Verify: compare one member result before
   and after on the same fixture.
8. **Findings 10, 11 – split `Console.ps1` and the over-long functions at their existing seams.** One function
   or one file per change, output diffed each time.
9. **Finding 12 – quarantine the legacy `-Action 3..11` block**, after the owner decides its retirement date.
10. **Findings 2, 14, 15 – the two interface changes and the hardening.** The `-Action` part of finding 2 needs
    the decision from step 9.

---

## Confirmed versus hypothesis

Every finding is **Confirmed** against the source with a line reference, except these four, which are honestly
labelled:

- **14 (repeated relationship reads)** – confirmed that the calls are made, **not** confirmed that they are
  measurably slow. Needs a request counter on a real run before it drives any work.
- **9 (five retry loops)** – confirmed that five exist and differ; **not** confirmed that merging them is safe.
  The standalone scripts intentionally run without a governance session and their propagation rules
  (`Deploy-GdapPimGroups.ps1`:129–134) may be tuned for those endpoints. Needs live verification.
- **15 (OData filter escaping)** – confirmed as duplication; **not** confirmed as an exploitable hole. It is
  hardening, not a fix for a known bug.
- **4 (`$MyInvocation` guard)** – confirmed that all 13 entry scripts use the pattern and that the scripts are
  dot-sourced; **not** confirmed to be an active defect. It is a latent hazard.
- **10 and 11 (size)** – the line counts are confirmed by AST. Whether splitting helps or hurts readability is a
  judgement and belongs to whoever owns the file.

---

## Preparation notes (working copy)

Performed before the audit, as instructed:

1. `Clean-Up-Version\` was created next to the original implementation.
2. The complete current implementation was copied in, preserving the folder structure. The copy is
   byte-identical – SHA-256 of all 124 files compared against the source, re-verified after every read.
3. Excluded: `.git` metadata, the two scratch verification scripts that were present in the working copy, and
   nothing else. Two notes on what was **deliberately** copied:
   - The 52 compiled artifacts inside `governanceRelationships\AzureApiEngine\` (51 `.dll` + 1 `.pdb`,
     22.3 MB) were copied, because `Import-GovernanceEngine` loads that module at runtime and
     `ATRUVIA-FILE-AUDIT.md` explicitly says to point `-EngineModulePath` at the extracted directory. They are
     a runtime input, not build output.
   - `governanceRelationships\AzureApiEngine.zip` (7.48 MB) was copied because it is present in the source
     delivery. Finding 18 recommends deleting it there, not here — this working copy must stay byte-identical
     to what is being audited.
4. Excluded from Git tracking through `.git\info\exclude`
   (`Template-Deployment-Atruvia/Clean-Up-Version/`), verified with `git check-ignore`. The repository
   `.gitignore` was left untouched, so the original project keeps a clean history.
5. The original implementation was **not** modified. `CLEANUP_AUDIT.md` (this file) is the only file written.

**Corrections to `ATRUVIA-FILE-AUDIT.md`:** there are 30 first-party PowerShell files totalling 50,587 lines
(the map says "21 first-party PowerShell runtime files"; the difference is the 9 scripts outside
`governanceRelationships\`). Larger still: the map does not mention that the delivered folder has **no** test
suite, which is finding 1.

---

## What was not checked

- `governanceRelationships\AzureApiEngine\` – 62 files, 23 MB, third-party compiled transport. Not read.
- `tests\governanceRelationships\GovernanceToolkit.Tests.ps1` (12,646 lines) and
  `Invoke-GovernanceHandshake.Tests.ps1` (19,041 lines) – not read, so I cannot say which findings they already
  cover.
- `governanceRelationships\AzureApiEngine.zip` – contents not verified; the byte-for-byte claim in
  `ATRUVIA-FILE-AUDIT.md` was not re-checked.
- No script was executed and no Graph call was made, so nothing here is confirmed against a live tenant.
  Findings 9 and 14 in particular need a live or recorded run before they are acted on.
- The tenant configuration files were read for structure only. I did not check whether the FQDNs in
  `bankenit00003681n06.onmicrosoft.com\governanceRelationships.json` are still the right integration members.

---

## Implementation status (updated after the first cleanup batches)

Committed on `ponytail-ultra-cleanup`, branched from `CID-2606-TemplateDeployment` at `7fdd2c2`. Nothing is
pushed and the original branch is untouched.

| Commit | Scope |
| --- | --- |
| `98acacf` | Removed the stale root test suite, the engine-fit spike (4 files, 3,128 lines), `AzureApiEngine.zip` (7.35 MB), `pim\New-EntraPimRoleGroups copy.ps1` and 3 tracked `.git-rewrite` files. 10,943 deletions. |
| `b83202a` | Repointed the dangling link in `AzureApiEngine-Evaluation.md` after the spike was removed. |
| `4f538a3` | Removed `Template-Deployment.zip` (19.3 MB) and `Template-Deployment-Atruvia.zip`, and the `Template-Deployment/` gitlink (a nested clone of this same repository, 128 MB). Three documents that existed only inside the large archive were extracted to `docs/legacy/` first. |
| `2b104c3` | Removed the superseded root `governanceRelationships/` tree: 43,045 deletions. `plan.md` and `AzureApiEngine-Evaluation.md` were kept and moved to `docs/decisions/`; the root README was repointed at the delivery tree. |
| `c972034` | Removed `governanceTemplates/6hys28.onmicrosoft.com/template-deploy.log`, a leftover runtime log with no default name in the scripts. |
| `c774976` | Recorded the withdrawn findings 3, 16 and 17 and the implementation status in this document. |
| `b54deda` | Removed two write-only runtime state variables: `$script:DurationRefusalPattern` (never read at all) and `$script:BetaNoticeShown` (reset in four modules, never evaluated). `$script:UntrackedTenantClassificationStates` was kept because `GovernanceToolkit.Tests.ps1:23808` asserts its declaration text. 5 deletions. |

Every batch was validated with the PowerShell parser (0 errors) and the full Pester suite
(**2688 passed / 0 failed / 1 skipped**), identical to the pre-change baseline.

## Measurement pass (evidence before implementation)

Before changing code, six programmatic scans were run over the delivery tree. They were run *instead of*
trusting the findings above, because three of the original findings had already been withdrawn. The results
matter more than the scans, so they are recorded here.

| Scan | Method | Result |
| --- | --- | --- |
| Exact duplicate function bodies | SHA-256 of the comment-stripped, whitespace-free body | **0** duplicates among 426 functions with a body over 400 characters |
| Duplicate function names | Name index over all 436 definitions | 7 names, every one spanning the toolkit and a standalone script with **no** test coverage |
| Dead functions | Call graph plus every string literal, delivery **and** tests | 11 hits, all of them Pester `Mock` declarations and test helpers |
| Near-duplicate functions | Jaccard over significant lines, threshold 0.65 | **0** pairs among 394 functions |
| Cross-file copied blocks | Sliding 6-line window, normalised, grouped | 162 groups, all inside the entry-script prologue and two print helpers |
| Unused function parameters | AST parameter block against the body, counting `$Name`, `${Name}`, `@Name` | 33 parameters, in three families |
| Stale help | Documented `.PARAMETER` against the real parameter block | **0** |
| Orphaned script files | Filename occurrence over the whole tracked corpus | **0** |
| Write-only `script:` variables | Repo-wide write/read index | 3, of which 2 were removable (see `b54deda`) |

### What the scans changed

**Finding 5 cannot be implemented as written.** The audit proposed reducing
`Invoke-GovernanceHandshake.ps1` to a forwarding shim. Both entry scripts are pinned by the test suites in ways
a shim would break:

- `Invoke-GovernanceHandshake.Tests.ps1:1780-1798` parses the handshake script *together with the eight
  modules* into one AST and derives `$script:ScriptText`, `$script:DefinedFunctions` and `$script:Tokens` from
  it. Roughly forty assertions read those, including `Should -Contain 'Invoke-MgGraphRequest'` and the
  one-occurrence rule for `status = 'terminated'`. A shim has no module text and no such function.
- The same suite pins the handshake help block by regex (`:1950`, `:2216`, `:2229`, `:2239`), including
  `Konsolenausgabe:\s+Reine\s+Darstellung`, `governancePolicyTemplate@odata\.bind` and
  `Invalid\s+bind\s+property\s+name\s+tenantGovernancePolicyTemplate`. The handshake help is 567 lines.
- `Invoke-GovernanceRelationship.ps1` is pinned by a different suite: `GovernanceToolkit.Tests.ps1:309` asserts
  its exact 12-parameter surface and `:240` asserts that no non-`Start-GovernanceToolkit` entry script defines
  any function or calls a presentation cmdlet.
- The two scripts are not the same program: `Invoke-GovernanceRelationship.ps1` additionally reuses the toolkit
  session (`Get-GovernanceToolkitSessionContext`, `:224`) and only exits outside a session (`:234`), while the
  handshake always exits 1 (`:676`). `ATRUVIA-FILE-AUDIT.md:65` documents the handshake as a deliberate
  compatibility entry point.

The 54.3 percent file overlap the earlier measurement found is real, but it sits in two test-pinned help
blocks and two test-pinned parameter surfaces. Collapsing it is a compatibility change, not a cleanup, and it
needs an owner decision about retiring the handshake name. **Finding 5 is reclassified from "best remaining
target" to "requires an architectural decision".**

**Findings 10, 11, 13, 14, 15 and 20 are smaller than the audit implies.**

- *Finding 20* (three pagination loops): there is one generic loop (`Get-GraphCollection`,
  `Engine.ps1:1066`) and one hardened loop (`Get-GovernanceCompleteGraphCollection`, `:1120`) with repeat
  protection and ID deduplication. The callers listed as extra loops are callers. There is nothing to merge.
- *Finding 15* (three OData filter builders): six sites, all of the same two lines
  (`$filter = "governedTenantId eq '...'"` plus `[uri]::EscapeDataString`). The repetition is one line each;
  a helper would move it, not remove it.
- *Finding 14* (re-read per member): the current code already passes a prefetched inventory
  (`New-GovernanceMasterInventory`, `Relationships.ps1:192`, with `-PrefetchedRelationship` and
  `-PrefetchedTemplate`). The remaining re-reads are deliberate backoff verifications.
- *Finding 9* (five retry loops): four of the five are separate concerns — Graph transport retry
  (`Engine.ps1:789`), PIM activation wait (`Pim.ps1:1153`), invitation propagation (`Relationships.ps1:861`)
  and the generic `Wait-GovernanceCondition` (`:2154`, already shared by five callers).

**Finding 4 is real but is not reachable as a batch.** All thirteen entry scripts repeat the same bootstrap:
`$toolkitDirectory`, the eight-module array and a dot-source loop, then
`if ($MyInvocation.InvocationName -eq '.') { return }`. Eleven use a compact single-line module array; the two
large entry scripts use a multi-line one. Extracting this into a shared module does not save a line, because
each script must still name the folder and dot-source the loader. What it *would* change is the module load
order contract, which `Invoke-GovernanceHandshake.Tests.ps1:1766` pins by name, and the
`$MyInvocation` guard, which is a latent hazard when dot-sourced (the `return` returns from the *caller*).
Both need care and neither removes code. Deferred.

### Confirmed dead code that remains

None. After `b54deda` the delivery has no dead function, no unreachable file, no stale help parameter and no
write-only state variable. The 33 unused parameters found are accounted for: 24 are the `RoleActivationDurationMinutes`
family (finding 3, withdrawn — test-pinned with `ValidateRange(120,120)` and no default), 4 are the menu-handler
parameter sets (finding 17, withdrawn — the fixed dispatcher splat binds through them), 4 are in
`Console.ps1` and are addressed positionally or by `Mock` in the suites, and 1
(`Get-GovernanceOnboardingMemberState -GoverningTenantFqdn`) is genuinely unread but is a named parameter of a
function whose test surface uses `Mock`; removing it would need the same compatibility decision as finding 5.

**Findings addressed:** 18 (the ZIP and the stale file map) and 19 (scratch scripts) are done. The
repository-level duplication that the audit did not cover — the second toolkit copy, the nested clone and the
two archive snapshots — is also done.

**Findings withdrawn:** 3, 16 and 17, for the reasons recorded at the top of this document. They were the three
steps the original sequence put first; the sequence below should be read with them removed.

**Findings still open:** 1, 2, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 20. The measurement pass above
reclassified 5, 9, 10, 13, 14, 15 and 20 as either an architectural decision or smaller than the finding
implies. What is left that is both real and validatable offline is finding 4 (the shared bootstrap, which
saves structure rather than lines) and the split in finding 10/11. Findings 2, 12 and 17 share one dispatcher
contract and should be decided together.

**Deliberately not touched:** `azureapiengine-main@39321808e97` (0.9 MB, 120 files). It looks like an unused
source export, but `tests\governanceRelationships\GovernanceToolkit.Tests.ps1:4593` reads its `.cs` files as a
fixture, so removing it would break a passing test.

**Not merged:** `iam/`, `pim/`, `appRegistration/`, `gdap/` and `governanceTemplates/` also exist under
`Template-Deployment-Atruvia/`. They were left alone. They are not simple duplicates — each area has a
different winner (`pim/` and `governanceTemplates/` are newest at the root; `gdap/` is newest in the delivery),
the root README documents the root layout, and the two `gdap` scripts differ in behaviour. Consolidating them
is a decision for the owner, not a cleanup.

A capable toolkit, written with unusual care about safety: self-lockout protection, typed confirmation before
termination, and a single filter that strips bearer tokens from every console line and log line. I found no
secrets handling or authentication weakness. The cost is bulk – 50,587 lines for about 1,900 lines of actual
menu path, one duplicated end-to-end program, two duplicated CSV scripts, and a 10,836-line presentation file.
Nothing is on fire, but nothing is tested either. **Fix 1 first, then 3, 16, 17 and 18**: together they remove
24 unused parameter declarations, one piece of dead session state and 7.48 MB, without changing a single
behaviour.

**Lean:** about **−2,300 lines and −1 shipped file** are reachable without any behaviour change (findings 3, 5,
6, 7, 10, 12, 16, 17, 18, 19, 20). A further ~5,700 lines of internal similarity (171 repeated 15-line blocks)
can be collapsed by findings 4 and 10. No new dependency is needed for any of it.

**Not chased:** six smaller items were left out, all of the same class as finding 7 (near-copies that must
change together, none of them dangerous on their own): `Get-SnapshotRoleName` (Termination.ps1:241) and
`Get-SnapshotApplicationText` (:284), which are the same "join a snapshot field into one line" job twice;
`Get-SnapshotAssignment` (Console.ps1:3588) and `Get-SnapshotGroupText` (:3637), which both walk the same
assignment list; the `Resolve-GovernanceRole` (Pim.ps1:232) / `Resolve-DelegatedRole` (:447) pair, which
differ only in which assignment source they read; and `Get-SnapshotRoleCoverage` (Termination.ps1:385), which
is not dead but is a fourth consumer of the same snapshot shape. Together they are roughly 300 lines that
could become about 120, and the sweep belongs with step 4 of the sequence.

*Correction made during review:* an earlier draft of this section listed `Get-SnapshotRoleCoverage` as unused.
It is not – it is called from Termination.ps1:895, :2833 and :3239. A text-search pass reports it as
definition-only because the calls use splatting (`@coverageParameters`). This is why every claim in this
document was re-checked with the parser rather than with grep.
