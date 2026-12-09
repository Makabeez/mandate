# Mandate: Olympix pre-audit review

> **Note (2026-12-09).** This file describes commit `776d990`, the one Olympix scanned. Later changes, including fixes for findings listed here as Open, are in `OLYMPIX_RESPONSE.md`.

## 1. Summary

| Field | Value |
|---|---|
| Project | Mandate (github.com/Makabeez/mandate): USDC accounts operated by an AI agent under on-chain limits |
| Source reviewed | branch `olympix-review`, commit `d7241215aff9215b185d2b48bc9545bd9a377d82` (starting point; its code is the "before" state) |
| Date | 2026-12-07 |
| Review level | Max (Critical, High, Medium, Low, plus Informational) |
| Solidity compiler | 0.8.30 (`foundry.toml`: evm_version cancun, optimizer on, 200 runs) |
| Tooling | Slither 0.11.6 (102 detectors), Foundry forge 1.7.1 |
| Scope | Every production contract under `src/` (6 files). Excluded: `test/`, `script/`, `lib/`, `broadcast/`, `agent/`, `app/`, `aomi/` |
| Result | 29 findings: 0 Critical, 1 High, 3 Medium, 12 Low, 13 Informational, as rated by the reviewer or Slither. After triage, the only confirmed Medium is F-01; the High (F-16) and two Medium (F-17, F-18) are Slither false positives. 3 Fixed, 5 Open, 15 Accepted risk, 6 False positive |

Line numbers in this document refer to the files **after** the fixes.

### Reviewed files

| Path | SHA-256 before review | SHA-256 after fixes |
|---|---|---|
| `src/MandateAccount.sol` | `f68642be8e79284ef78e3541e411326856f1827c3407dec14249fd65290988c9` | `d41dc3fa6ecd133fa5164cde16f045cfc85c2dcc29feea2ab746241a800714b4` |
| `src/MandateFactory.sol` | `8f6bf1274e36b06e1510dfbc0b40113ffa8b1b8794b907356cacbc0eb6d06ef6` | `4910c373156d3e254ae4d80f27edd09a62ed125c8ba88e7b9844b2e40af2a513` |
| `src/valuers/BalanceValuer.sol` | `0f2cb4e4d508b9e443cb9540f607955099a9189a4459ed8419b6ad6a663e9ec8` | `8ec06bc64e0ee3e0424e84067d39ca759a6486d3465538bf244ba3649500a41d` |
| `src/valuers/ERC4626Valuer.sol` | `f621340dbe3dfed39071cc64f279d7ecccac88d66bcf0b813ed1016a0d0a8f64` | `bcc8b8953e353ab616e5d604d8a0adb2fb2d1787535cf252078ecfe847bfc7e1` |
| `src/interfaces/IValuer.sol` | `d929ba1c39970da1498ece598778d69aee00eaa23ac721b1a634dc5f5a4af249` | `d929ba1c39970da1498ece598778d69aee00eaa23ac721b1a634dc5f5a4af249` (unchanged) |
| `src/interfaces/IERC20.sol` | `fd2093857ec672cbeda4c276a287f4015201ab574feef714583a9dd1301cabe8` | `fd2093857ec672cbeda4c276a287f4015201ab574feef714583a9dd1301cabe8` (unchanged) |

### Behavior changes made by the fixes

- **F-02:** `MandateFactory`, `MandateAccount`, `BalanceValuer` and `ERC4626Valuer` constructors, and `setVenue` (for the valuer), now revert with the new error `NotAContract()` when the given address has no code. A zero USDC address still reverts with `ZeroAddress` first. Previously such inputs were accepted and produced a broken deployment or valuer.
- **F-29:** `setVenue(venue, active = true, ...)` now reverts with `NotAContract()` if `venue` has no code. Deactivating a venue (`active = false`) still works for any address, so the owner can always revoke.
- **F-06:** an agent `approve` on USDC whose spender word has non-zero upper 96 bits is now a breach (`BAD_APPROVE`, account frozen). Before, the policy read only the low 160 bits.
- **No behavior change:** old finding tags were removed from source comments (they would clash with the numbering in this report), and the unused internal helper `_argAddress` was deleted.
- **ABI note:** the new `NotAContract` error exists in four contracts. The JSON files under `abi/` were out of scope and were not regenerated.
- **Script note:** `script/Deploy.s.sol` passes a USDC address to the factory; on a chain where that address has no code, the deploy now reverts (intended, see F-02).

## 2. Findings

IDs were assigned after the first review and first Slither run (F-01 to F-27). F-28 and F-29 were raised by the second review round. Slither found the same 26 results before and after the fixes (no new detector output), so no Slither finding was added later.

| ID | Severity | Source | Title | File:line | Status | Fix / reason |
|---|---|---|---|---|---|---|
| F-01 | Medium | review | A failing venue valuer blocks `withdraw`, `unfreeze` and `resetHighWaterMark` | `src/MandateAccount.sol:226-234`, `:257-268`, `:356-362` | Open | These functions value every venue first. Workarounds exist (`ownerExecute(usdc.transfer)`, or swap the valuer with `setVenue`). A real fix has to define how the HWM behaves when a valuer fails: owner decision (section 4). |
| F-02 | Low | review | USDC, valuer, receipt and vault addresses were not checked for code (reviewer rated Medium; lowered because it needs a deployer or owner mistake) | `src/MandateAccount.sol:117`, `:291`; `src/MandateFactory.sol:24`; `src/valuers/BalanceValuer.sol:16`; `src/valuers/ERC4626Valuer.sol:21` | Fixed | Codeless addresses now revert with `NotAContract`. A valuer with no code would have made every NAV read revert; an immutable codeless receipt could never be corrected. |
| F-03 | Low | review | Venue USDC allowances survive `freeze`, `setAgent` and expiry | `src/MandateAccount.sol:131-136`, `:249-252`, `:270-273`, `:296-299` | Open | Only deactivating a venue revokes its allowance. Revoking on freeze or `setAgent` changes how the account behaves on unfreeze: owner decision (section 4). Re-raised by the second review round. |
| F-04 | Low | review | The factory's per-agent index goes stale after `setAgent`, and anyone can list a mandate under any agent | `src/MandateFactory.sol:28-35`, `:45-47`; `src/MandateAccount.sol:270-273` | Open | Keeping the index in sync needs the account to call the factory, which is a new feature. Funds are not affected. Decision in section 4. |
| F-05 | Low | review | Venue slots are permanent: 8 per account for life, and deactivated venues are still valued on every NAV read | `src/MandateAccount.sol:285-289` | Open | Freeing a slot means adding a venue-removal function (new feature). Decision in section 4. |
| F-06 | Informational | review | `approve` policy ignored the upper bits of the spender word, so policy and token could read different addresses | `src/MandateAccount.sol:333-336` | Fixed | A spender word that is not a clean address now returns `BAD_APPROVE`. |
| F-07 | Low | review | A short-lived valuation spike (donation or flash-loan price push) can ratchet the HWM through the permissionless `poke()`, then trip a freeze | `src/MandateAccount.sol:206-215`; `src/valuers/ERC4626Valuer.sol:27` | Accepted risk | Worst case is a griefing freeze that the owner can undo; funds cannot leave. Mitigation is choosing venues whose share price is hard to move. |
| F-08 | Informational | review | Revert data from a valuer that looks like `PolicyBreach(x)` freezes the account with a misleading reason | `src/MandateAccount.sol:150`, `:374-382` | Accepted risk | Valuers are set by the owner and trusted. The freeze itself is safe. |
| F-09 | Informational | review | `ERC4626Valuer` uses `convertToAssets`, which can overstate what is redeemable now (fees, liquidity) | `src/valuers/ERC4626Valuer.sol:27` | Accepted risk | Chosen so NAV stays stable. Pick vaults without exit fees or liquidity gates. |
| F-10 | Informational | review | `selfArgMask` guards only the first 8 static ABI words | `src/MandateAccount.sol:347-352` | Accepted risk | A venue function with its recipient in a later or dynamic position cannot be guarded. The owner must allowlist only selectors whose recipient is in a static word 0 to 7. |
| F-11 | Informational | review | `maxLossPerCallBps = 0` plus vault rounding makes honest deposits breach | `src/MandateAccount.sol:198`, `:385` | Accepted risk | A rounding loss of 1 to 2 wei counts as a loss. Configure at least 1 bps. |
| F-12 | Informational | review | `ownerExecute` moves funds without scaling the HWM (on Arc it can also send native USDC via `value`) | `src/MandateAccount.sol:238-247` | Accepted risk | Intended owner escape hatch. After use, the next `poke` freezes unless the owner calls `unfreeze` or `resetHighWaterMark`. |
| F-13 | Informational | review | USDC sent straight to the account (not via `deposit`) does not raise the HWM, so drawdown protection can start at zero | `src/MandateAccount.sol:219-224`, `:206-215` | Accepted risk | Fund through `deposit`, or call `poke()` after a direct transfer. |
| F-14 | Informational | review | The venue call copies unbounded return data into memory (return bomb) | `src/MandateAccount.sol:182-183` | Accepted risk | It only costs the agent's own gas, and venues are owner-allowlisted. |
| F-15 | Informational | review | Custom errors such as `BadLimits`, `InsufficientIdle`, `WrongAsset` carry no context arguments (reviewer rated Low; no security impact) | `src/MandateAccount.sol:92-100`; `src/valuers/ERC4626Valuer.sol:16` | Accepted risk | Changing error signatures would break off-chain decoders and the JSON in `abi/`. Diagnostics only. |
| F-16 | High | Slither | reentrancy-balance: `navBefore` is reused after `target.call` in `__run` | `src/MandateAccount.sol:177`, `:182`, `:198` | False positive | The snapshot is the "before" side of the loss-per-call check. Re-entry is blocked: `execute` holds the lock and `__run` only accepts calls from the account itself. |
| F-17 | Medium | Slither | incorrect-equality: `navBefore == 0` in `withdraw` | `src/MandateAccount.sol:232` | False positive | The comparison only avoids a division by zero. |
| F-18 | Medium | Slither | reentrancy-no-eth: `execute` writes state after `this.__run` | `src/MandateAccount.sol:131-158` | False positive | The call is to the same contract and `execute` is `nonReentrant`. |
| F-19 | Low | Slither | reentrancy-benign in `deposit`, `execute` and `withdraw` | `src/MandateAccount.sol:219-224`, `:145`, `:226-234` | False positive | All three are `nonReentrant` and call only USDC or the contract itself. |
| F-20 | Low | Slither | missing-zero-check: `agent_` in the constructor and `setAgent` | `src/MandateAccount.sol:121`, `:270-273` | Accepted risk | Intended: a zero agent disables the agent. |
| F-21 | Low | Slither | missing-zero-check: `target` in `__run` and `ownerExecute` | `src/MandateAccount.sol:170`, `:182`, `:238-244` | False positive | An agent call to a zero target is blocked by policy (`NOT_ALLOWED`) before `__run`. `ownerExecute` is the owner's unrestricted hatch. |
| F-22 | Low | Slither | calls-loop: valuer calls inside loops | `src/MandateAccount.sol:177`, `:188`, `:359` | Accepted risk | Bounded by `MAX_VENUES = 8`. The liveness risk is tracked as F-01. |
| F-23 | Low | Slither | timestamp comparisons (expiry) | `src/MandateAccount.sol:134`, `:164`, `:385` | Accepted risk | Expiry works at day scale; block timestamp drift does not matter. |
| F-24 | Informational | Slither | inline assembly in `_policyReason` | `src/MandateAccount.sol:374-382` | Accepted risk | Reviewed: reads the selector and one word of a 36-byte buffer, only after a length check, and returns zero on a selector mismatch. |
| F-25 | Informational | Slither | low-level calls | `src/MandateAccount.sol:182`, `:244` | Accepted risk | Needed for generic venue calls and the escape hatch. Success is always checked. |
| F-26 | Informational | Slither | naming-convention: `__run` is not mixedCase | `src/MandateAccount.sol:170` | Accepted risk | The name marks an internal-only entry point. Renaming changes the ABI. |
| F-27 | Informational | Slither | immutable-states: `owner` could be `immutable` (Slither rates it Optimization) | `src/MandateAccount.sol:58` | Open | There is no ownership transfer today. Choose between `immutable` and a two-step transfer (section 4). |
| F-28 | Low | review (round 2) | `_policyReason` supposedly returns a reason for a 36-byte error that is not `PolicyBreach` | `src/MandateAccount.sol:374-382` | False positive | The function returns `bytes32(0)` explicitly on a selector mismatch. A valuer reverting with `Panic(0x11)` gives `CallReverted` and no freeze (tested). |
| F-29 | Low | review (round 2) | `setVenue` accepted a venue address with no code, so `execute` reported success for a call that did nothing | `src/MandateAccount.sol:283` | Fixed | Activating a venue with no code now reverts with `NotAContract`. Deactivation stays possible for any address. |

## 3. Tests

**Command** (project root, default profile, 512 fuzz runs): `forge test`

**Result:** 63 passed, 0 failed, 0 skipped (3 suites).

**Test files**

- `test/MandateAccount.t.sol`: existing suite, 24 tests, unchanged (regression check for every fix).
- `test/OlympixFindings.t.sol`: existing suite, 14 tests, all still passing. Only names and comments changed: tests that match a finding in this report carry its ID, and `test_regress_*` tests guard fixes that were already in the starting code (gas starvation, `note` after expiry, zero-USDC factory) and match no finding here.
- `test/ReviewFindings.t.sol`: new suite, 25 tests.
- `test/mocks/Mocks.sol`: added `ReentrantVenue` and `PanicValuer`. Existing mocks unchanged.

| Test | Finding IDs | What it shows |
|---|---|---|
| `test_F01_brokenValuerBlocksWithdraw_workaroundsWork` | F-01, F-22 | A reverting valuer blocks `withdraw`; `ownerExecute` and a valuer swap recover funds |
| `test_F01_brokenValuerBlocksUnfreezeAndReset_freezeStillWorks` | F-01 | `unfreeze` and `resetHighWaterMark` also revert; `freeze` still works |
| `test_F02_factoryRejectsCodelessUsdc`, `test_F02_accountRejectsCodelessUsdc` | F-02 | Constructors revert with `NotAContract` |
| `test_F02_setVenueRejectsCodelessValuer` | F-02 | New venue and valuer swap with a codeless valuer revert; state unchanged |
| `test_F02_valuersRejectCodelessAddresses` | F-02 | `BalanceValuer` and `ERC4626Valuer` reject codeless inputs; valid input still works |
| `test_F03_allowanceSurvivesFreezeAgentChangeAndExpiry` | F-03 | After freeze, `setAgent` and expiry, a venue can still pull its allowance |
| `test_F03_deactivateVenueRevokesAllowance`, `test_F03_activeVenueUpdateKeepsAllowance`, `test_F03_revokedVenueCannotPull` | F-03 | Deactivation revokes the allowance (the covered case); active updates leave it |
| `test_F04_agentIndexStaleAfterSetAgent`, `test_F04_factoryIndexSpoofable` | F-04 | Index is stale after `setAgent`; a third party can add an entry |
| `test_F05_venueSlotsNeverFreed` | F-05, F-22 | 9th venue reverts after a deactivation; loops stay bounded at 8 |
| `test_F06_dirtySpenderWordIsBadApprove`, `test_F06_cleanSpenderWordStillApproves` | F-06 | Dirty spender word freezes with `BAD_APPROVE`; clean approve works |
| `test_F07_transientSpikeRatchetsHwmThenFreezes` | F-07 | `poke` ratchets the HWM on a spike, then freezes when it unwinds |
| `test_F08_valuerCanSpoofBreachReason` | F-08, F-24 | Valuer revert data produces `Breach("DRAWDOWN")` |
| `test_F11_zeroLossBpsPlusRoundingBreaches_tenBpsDoesNot` | F-11 | With 0 bps, rounding trips `LOSS_PER_CALL`; with 10 bps the same deposits pass |
| `test_F12_ownerExecuteTransferThenPokeFreezes` | F-12 | Raw transfer out then `poke` freezes; `unfreeze` rebases |
| `test_F13_directTransferDoesNotRaiseHwm_pokeDoes`, `test_F13_unfundedHwmLeavesDrawdownFloorAtZero` | F-13 | Direct funding leaves the HWM stale until `poke` |
| `test_F16_venueCannotReenterPoke`, `test_F16_venueCannotCallRunDirectly` | F-16 | A venue calling `poke` or `__run` mid-call fails with `Reentrancy` / `NotSelf` and the account is not frozen |
| `test_F17_withdrawOnEmptyAccountDoesNotRevert` | F-17 | `navBefore == 0` path is safe |
| `test_F18_venueCannotReenterExecute` | F-18 | Re-entering `execute` fails with `Reentrancy` |
| `test_F19_venueCannotReenterDeposit`, `test_F19_venueCannotReenterWithdraw` | F-19 | A venue cannot reach `deposit` or `withdraw` |
| `test_F20_zeroAgentCannotAct` | F-20 | A zero agent disables the agent; the owner can set one later |
| `test_F21_zeroTargetIsPolicyBreach` | F-21 | Zero target is a `NOT_ALLOWED` breach |
| `test_F23_expiryBoundary`, `test_expiry` (existing) | F-23 | Expiry is an exact `>=` boundary |
| `test_F25_ownerExecuteFailureBubbles` | F-25 | A failing owner call reverts with `VenueCallFailed` |
| `test_F28_nonPolicyBreachErrorIsNotAFreeze` | F-28, F-24 | A `Panic(0x11)` valuer revert is a plain revert, not a freeze |
| `test_F29_setVenueRejectsCodelessActiveVenue`, `test_F29_codelessVenueCannotMakeExecuteReportSuccess` | F-29 | Codeless active venue rejected; deactivation allowed |
| `test_regress_*` (5 tests in `OlympixFindings.t.sol`) | none | Regression for fixes already present in the starting code |
| `MandateAccount.t.sol` (24 tests, 2 fuzz) | F-02, F-06, F-29 (regression) | Theft, limit, access-control and approve tests still pass after the fixes |

No test covers F-09, F-10, F-14, F-15, F-26 or F-27 (design or style observations with no executable reproduction in the mocks).

## 4. Open items

Every finding not marked Fixed is listed. "Open" items need your decision.

**Open (decision needed)**

- **F-01, Medium: a broken valuer can block `withdraw`, `unfreeze` and `resetHighWaterMark`.** If any venue's valuer reverts (paused or upgraded vault), these three owner functions revert. Funds are not locked: `ownerExecute(usdc.transfer)` or swapping the valuer works. Decide: (a) value venues with a failure-tolerant read inside `withdraw` and define the HWM in that case (for example freeze and rebase later), or (b) keep as is and document the workarounds.
- **F-03, Low: venue allowances outlive a freeze, a new agent or expiry.** An allowlisted venue can still pull USDC up to the allowance the agent granted, without the account's checks. Decide whether `freeze` and `setAgent` should revoke all venue allowances. Until then, deactivating a venue revokes its allowance.
- **F-04, Low: the factory's agent index is not authoritative.** After `setAgent` it still lists the old agent, and anyone can list a mandate under any agent. It affects only leaderboards, not funds. Decide: add an account-to-factory sync, or rename and document it as "initial agent" and have indexers read `AgentSet` events.
- **F-05, Low: venue slots are never freed.** After 8 venues the account cannot add more, and every old valuer is still called on every NAV read. Decide: add a removal function (needs zero exposure and zero allowance) or create a new account when full.
- **F-27, Informational: `owner` can never change.** A lost owner key means no one can operate or withdraw. It also blocks a later move to a Safe. Decide: make it `immutable`, or add a two-step ownership transfer.
- **Already-deployed instances.** Any account or factory deployed from the starting code runs the old bytecode and lacks the fixes for F-02, F-06 and F-29. Decide whether to redeploy. The JSON in `abi/` also needs regenerating (new `NotAContract` error); it was out of scope here.

**Accepted risk (confirm you are comfortable)**

- F-07 (spot-price spike ratchets the HWM), F-08 (valuer can fake a breach reason), F-09 (`convertToAssets` can overstate), F-10 (mask covers 8 static words), F-11 (use at least 1 bps), F-12 (`ownerExecute` skips HWM scaling), F-13 (fund through `deposit` or call `poke`), F-14 (return bomb costs only agent gas), F-15 (errors without context), F-20 (zero agent disables the agent), F-22 (valuer loops bounded at 8), F-23 (day-scale expiry), F-24 (assembly reviewed), F-25 (low-level calls required), F-26 (`__run` name kept).
- Common risk in plain language: most of these depend on the owner allowlisting only trustworthy venues, valuers and selectors. None lets the agent take funds past the mandate limits.

**False positive (no action)**

- F-16, F-17, F-18, F-19, F-21 (Slither) and F-28 (review): each is blocked by the reentrancy guard, the self-call check, a policy check or an explicit return, and each has a test.

## 5. Audit Provenance

The Audit Provenance table exactly as the reviewers produced it. Round 1 reviewed the starting code, round 2 the code after the first fixes, round 3 the final code (after F-29).

Round 1

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 6 | insufficient-constructor-parameter-validation, residual-token-allowances-after-external-calls, custom-error-context-parameters |

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| functional-auditor | yes | 9 | — |

Round 2

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 6 | residual-token-allowances-after-external-calls, incomplete-data-format-validation, missing-contract-address-validation-in-low-level-calls |

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| functional-auditor | yes | 6 | — |

Round 3

| Subagent | Dispatched | Files audited | Corpus rules cited |
|---|---|---|---|
| solidity-auditor | yes | 6 | none |

Static analysis and tests: Slither 0.11.6 run before and after the fixes (`slither . --filter-paths "lib/|test/|script/"`, 26 results both times, identical detectors); Foundry forge 1.7.1, `forge test`, 63/63 passing. Both reviewers were run with severity level max and target chain ARC-TESTNET (the default; no chain was named).
