# Mandate: response to the Olympix BugPoCer report and mutation testing results

| Field | Value |
|---|---|
| Project | Mandate (github.com/Makabeez/mandate) |
| Commit Olympix scanned | `776d9903df87764261e04cc56d2885d587f57951` (branch `olympix-review`) |
| Reports answered | BugPoCer Lite Scan (8 issues, 10 findings) and Mutation Testing Results (136 mutants, 35 survived) |
| Response branch | `olympix-response` |
| Date | 2026-12-09 |
| Tests | `forge test`: 121 passed, 0 failed (5 suites) |

## 1. Overview

| # | Report section | Issue | Severity | Verdict | Status |
|---|---|---|---|---|---|
| O-01 | 5.1.1 | CREATE nonce front-run redirects scripted USDC approval | Medium | True positive | Fixed |
| O-02 | 5.1.2 | Withdraw depends on external valuer reads | Medium | True positive | Fixed |
| O-03a | 5.1.3 a | Stale USDC approval to venue persists after call | Medium | True positive | Fixed, one bounded case remains (see below) |
| O-03b | 5.1.3 b | Stale allowance above lowered cap | Medium | True positive | Fixed |
| O-04a | 5.1.4 a | Stale high-water mark as drawdown reference | Medium | True positive | Fixed |
| O-04b | 5.1.4 b | HWM rescale ignores stale HWM below NAV | Low | True positive | Fixed |
| O-05 | 5.2.1 | Permissionless agent attribution without consent | Low | Design decision | Acknowledged, documented |
| O-06 | 5.2.2 | Stale agent index not synced with setAgent | Low | Design decision | Acknowledged, documented |
| O-07 | 5.2.3 | Donation inflates venue value, cap grief freeze | Low | Design decision | Acknowledged (accepted risk) |
| O-08 | 5.2.4 | Floor rounding trips zero loss limit | Low | Design decision | Acknowledged, documented |
| M | Mutation testing | 35 surviving mutants | n/a | 31 test gaps, 4 equivalent | 31 killed by new tests |

Six findings are fixed in the contracts. Four Low findings are design decisions that I acknowledge and document. The mutation survivors were all test gaps; none was a bug.

### Files changed

| Path | SHA-256 at the scanned commit | SHA-256 after this response |
|---|---|---|
| `src/MandateAccount.sol` | `d41dc3fa6ecd133fa5164cde16f045cfc85c2dcc29feea2ab746241a800714b4` | `847a9cd8a931d22d2f20e31a4b656b402d07e993852e43a5e74a26e4059b0363` |
| `src/MandateFactory.sol` | `4910c373156d3e254ae4d80f27edd09a62ed125c8ba88e7b9844b2e40af2a513` | `1ea197245e70196e0c0ad1425a119cab850df6cdaf7a21539df5dc7c553baea7` |
| `src/valuers/ERC4626Valuer.sol`, `src/valuers/BalanceValuer.sol`, `src/interfaces/*` | unchanged | unchanged |

Tests: new `test/BugPoCerFindings.t.sol` (26 tests) and `test/MutationGaps.t.sol` (32 tests). Three existing tests asserted the old behavior of a now-fixed issue and were rewritten: `test_F01_brokenValuerNoLongerBlocksWithdraw`, `test_F03_allowanceRevokedOnFreezeAndAgentChange`, and the factory event test.

### Behavior changes

- `MandateFactory.create` deploys with CREATE2. Account addresses change; nothing else does.
- `withdraw` no longer reverts when a valuer fails. In that case the high-water mark is not rescaled and `HwmRescaleSkipped(amount)` is emitted.
- After every agent call to a venue, that venue's remaining USDC allowance is set to 0. The agent must approve before each deposit.
- `freeze`, any breach, and `setAgent` revoke the USDC allowance of every venue. `poke` does the same once the mandate has expired.
- `setVenue` revokes a venue's allowance when it is larger than the new cap (before: only on deactivation).
- The high-water mark is raised to the live NAV before an agent call's checks and before a withdrawal's rescale.

### Deployment

**Update, 2026-12-10: redeployed.** Built from commit `0157059` of this branch (the contracts are identical to `96d0f14`; that commit only adds the agent's owner filter).

| Contract | Arc mainnet |
|---|---|
| MandateFactory (v2) | `0x262D400CF1608f5C5F280fdFFe54b2c50F1c0387` |
| MandateAccount (v2, live, 5 USDC) | `0xe2F10cC0D1A12764Df0fC29BFB5ac791c442a622` |
| ERC4626Valuer (Steakhouse Prime USDC) | `0x55c7185A6ca93b66a7dF371Ea4b3dcbf40da595B` |

The v1 contracts (factory `0xb3F3…307e`, mandate `0xEa08…6d57`) are retired: the mandate had expired on Oct 30, and its balance was withdrawn to the owner on Dec 10.

First live run of the fixed code (Dec 10, 23:02 UTC). The agent, signing through its Circle Agent Wallet, swept 4.5 USDC into Steakhouse Prime through `execute`:

| Step | Transaction |
|---|---|
| approve (exact 4.5 USDC, through `execute`) | `0x69d6ea98250ec6c93c609d9fc57f9e7cddba5017b948bae65c018688c19e868f` |
| deposit | `0x40af2bc62e1a02959a538a0a239d9d2c4bb3714c485a829d816c4cfe4ee56357` |
| decision note | `0xdd54b1b15890e95899ae972eabe161430c2b29cf64e0491e859fc82f2137d4d0` |

State after the run: USDC allowance from the mandate to the vault is `0` (O-03 revoke after the venue call), idle 0.5 USDC, NAV and high-water mark both 5.000000 USDC.

## 2. BugPoCer findings

### O-01 (5.1.1) CREATE nonce front-run. Medium. True positive, fixed

Agreed. The factory used plain CREATE, so the next address depended only on the factory nonce, and the documented script approved USDC to an address it had only simulated.

**Fix.** `create` now uses CREATE2 with `salt = keccak256(abi.encode(msg.sender, _byOwner[msg.sender].length))`. `msg.sender` is also a constructor argument, so it is part of the init code hash. The address depends only on the caller's own inputs, and nobody else can deploy to it. The same owner can still create several identical mandates because the salt includes the owner's own count.

**Tests.** `test_O01_frontRunCannotTakeSimulatedAddress` replays your PoC: the attacker's `create` lands first with identical arguments, the victim still gets the simulated address, and the approve and deposit reach the victim's own account. `test_O01_sameOwnerSameArgsGetsDistinctAccounts`.

### O-02 (5.1.2) Withdraw depends on valuer reads. Medium. True positive, fixed

Agreed. This was F-01 in my own submission, left open for a design decision. That decision is now made.

**Fix.** `withdraw` reads NAV through a new `_tryNav()` that cannot revert. Each valuer is called with a low-level `staticcall` and a gas budget of `VALUER_GAS = 1_000_000`. A revert, running out of that budget, fewer than 32 bytes of return data, or an overflow of the sum all count as "NAV unavailable". The USDC transfer happens either way.

- NAV available: the mark is rescaled as before.
- NAV unavailable: the mark is left unchanged and `HwmRescaleSkipped(amount)` is emitted.

Leaving the mark unchanged is the strict choice. The mark is then too high for the remaining funds, so the account reads as below its floor and freezes on the next `poke` or agent call, until the owner replaces the valuer and rebases with `unfreeze` or `resetHighWaterMark`. It can never loosen the agent's limits.

`poke`, `unfreeze`, `resetHighWaterMark` and `nav()` still need working valuers. They are not part of the withdraw guarantee, and `freeze` needs no valuation.

**Tests.** `test_O02_pausedVenueDoesNotBlockWithdrawOfIdleUsdc` (your PoC with the paused vault), `test_O02_markStaysStrictUntilOwnerRebases`, `test_O02_gasBurningValuerDoesNotBlockWithdraw`, `test_O02_valuerReturningNoDataDoesNotBlockWithdraw`, `test_O02_overflowingValuersDoNotBlockWithdraw`, `test_O02_overflowOnIdlePlusDeployedDoesNotBlockWithdraw`, `test_O02_healthyWithdrawStillRescalesAndEmitsNoSkip`, `test_F01_brokenValuerNoLongerBlocksWithdraw`.

### O-03 (5.1.3) Residual USDC allowances to venues. Medium. True positive, fixed

Agreed on both findings.

**Fix for a (allowance outlives the call).**

1. At the end of every agent call whose target is a venue, `__run` sets that venue's USDC allowance to 0. Approve 600 then deposit 100 leaves 0, not 500.
2. `_breach` (every freeze caused by the agent or by `poke`), `freeze()` and `setAgent()` revoke the allowance of every venue.
3. `poke()` revokes every allowance once `block.timestamp >= limits.expiry`. Expiry has no transaction of its own, so this gives anyone a way to clear allowances after it.

I did not reset allowances at the end of every `__run` as suggested, because `approve` is its own agent call: the allowance would be gone before the deposit that needs it.

**Fix for b (allowance above a lowered cap).** `setVenue` now revokes the venue's allowance when the venue is deactivated or when the allowance is larger than the new cap.

**What remains.** Between an agent `approve` and the next call to that venue, the venue holds an allowance of at most its current cap. A compromised venue could pull that amount in that window. The amount is bounded by what the owner allows that venue to hold, and it is cleared by the next venue call, a cap cut below it, deactivation, a freeze, an agent change, or a `poke` after expiry. Removing the window entirely needs the account to approve and call in one step, which is a redesign I am not doing in this response.

**Tests.** `test_O03a_leftoverAllowanceRevokedAfterVenueCall` (your PoC a), `test_O03a_eachDepositNeedsItsOwnApproval`, `test_O03a_callToOneVenueKeepsAnotherVenuesAllowance`, `test_O03a_approveItselfIsNotRevoked`, `test_O03a_breachRevokesAllAllowances`, `test_O03a_ownerFreezeRevokesAllAllowances`, `test_O03a_setAgentRevokesAllAllowances`, `test_O03a_pokeAfterExpiryRevokesAllAllowances`, `test_O03b_capCutRevokesLargerAllowance` (your PoC b), `test_O03b_capCutBelowAllowanceRevokes_capAtAllowanceKeeps`, `test_O03b_setVenueWithNoAllowanceMakesNoApproveCall`, `test_F03_allowanceRevokedOnFreezeAndAgentChange`.

### O-04 (5.1.4) High-water mark not ratcheted to live NAV. Medium and Low. True positive, fixed

Agreed on both findings.

**Fix for a.** `__run` now does `if (navBefore > highWaterMark) highWaterMark = navBefore;` before the venue call, so the drawdown check after the call measures from the live peak. If the call is rolled back, so is this write.

**Fix for b.** `withdraw` takes `max(highWaterMark, navBefore)` before the proportional rescale.

This means a short-lived valuation spike seen by an agent call or a withdrawal now raises the mark, as it already did through `poke()`. That is the same griefing-freeze case I listed as accepted risk (F-07 in my submission); it cannot move funds or loosen limits.

**Tests.** `test_O04a_lossIsMeasuredFromLivePeak` (NAV 1100 with a stored mark of 1000: the second lossy call now breaches DRAWDOWN at the 1045 floor of the true peak), `test_O04a_failedVenueCallDoesNotMoveTheMark`, `test_O04b_withdrawRatchetsBeforeRescale`, `test_O04b_withdrawBelowMarkKeepsProportion`, plus `test_mut_L145_*`.

### O-05 (5.2.1) Permissionless agent attribution. Low. Design decision

Acknowledged. `create` stays permissionless and the agent gives no consent on-chain, because an owner must be able to appoint an agent without that agent sending a transaction. No account funds are at risk.

The factory index is a hint, not a statement of consent. This is now written in the NatSpec of `mandatesRunBy`. Off-chain consumers should filter by owner before acting on an entry. I will add that owner filter to my treasury agent before the redeploy.

**Test.** `test_F04_factoryIndexSpoofable` (existing).

### O-06 (5.2.2) Stale agent index. Low. Design decision

Acknowledged. `mandatesRunBy` is a creation-time index and is now documented as such in NatSpec. Keeping it in sync would need a callback from every account to the factory on `setAgent`, plus array removal, for a view that no contract logic reads. The treasury agent already discovers its mandates by reading the live `agent()` of each account, and indexers can follow the `AgentSet` event.

**Test.** `test_F04_agentIndexStaleAfterSetAgent` (existing).

### O-07 (5.2.3) Donation grief freeze at the cap. Low. Design decision

Acknowledged as accepted risk, the same class as F-07 in my submission: a third party can cause a freeze that the owner undoes, and no funds can leave. The call is rolled back and the donated tokens stay in the account. The mitigation is operational: the agent leaves headroom under each cap instead of filling it exactly. Enforcing the cap only on the part a call adds would let a venue's total exceed its cap, which is worse.

Note on the PoC: its last two assertions are inverted, as your report says. My test asserts the real outcome.

**Test.** `test_O07_donationAtCapFreezes_ownerRecovers_noFundsLost`.

### O-08 (5.2.4) Zero loss limit and rounding. Low. Design decision

Acknowledged. `maxLossPerCallBps = 0` remains a valid setting because it is exact for venues valued 1:1 (`BalanceValuer`). For ERC-4626 vaults the setting must be at least 1 bps; this is now stated in the NatSpec of the `Limits` struct. The deployment default is 10 bps.

**Test.** `test_F11_zeroLossBpsPlusRoundingBreaches_tenBpsDoesNot` (existing).

## 3. Mutation testing

Olympix result at the scanned commit: 74% (101 killed of 136). I added `test/MutationGaps.t.sol` and re-applied all 136 mutants from the CSV to the scanned contracts: 132 killed (97%). The 101 mutants reported as killed are still killed. This was measured before the fixes in section 2, on contracts identical to the scanned commit.

For the code added in section 2, I wrote 43 mutants of my own over the new and changed lines. 42 are killed. The remaining one is equivalent: calling `_revoke(target)` when the target is USDC itself is a no-op.

### 3.1 Summary

I checked each of the 35 surviving mutants against the source.

- **0 are bugs.** In every case the contract does the right thing; the test suite just did not prove it.
- **31 were test gaps.** Each now has a test that fails when the mutant is applied.
- **4 are equivalent mutants** (`storage` and `memory` swapped on a variable that is only read). They change gas, not behavior, so no test can tell them apart. Acknowledged, no action.

The gaps that mattered most, because the untested line guards funds or access:

1. **M-08, total deployed cap (`dep > maxDeployed`).** No test moved funds into two venues, so the per-venue cap always tripped first and the account-wide cap was never exercised.
2. **M-15, `freeze()` access control.** The owner-surface test checked every owner function except `freeze`. Without `onlyOwner`, anyone could freeze any account.
3. **M-27, agent USDC calls other than `approve`.** The only test sent `transfer` to a non-venue address, which a later check also rejects. A `transfer` or `transferFrom` aimed at an active venue was not tested.
4. **M-03, high-water mark update inside `execute`.** Tests raised the mark through `poke()` only. Nothing proved that a successful agent call raises it, or that it never lowers it.
5. **M-33, limit validation.** No test submitted a single out-of-range limit. A `maxLossPerCallBps` above 10000 would make every agent call revert.
6. **M-30 and M-31, short calldata on a guarded argument**, and **M-26, short `approve` calldata.** Both must end in a recorded breach, not a bare revert.

The 15 event mutants (an `emit` removed) matter for this project in particular: the dashboard and the agent's audit trail are built from these events.

### 3.2 Every surviving mutant

Line numbers are those of the tested commit.

| ID | Location | Original | Mutant | Class | Status now | Test that kills it |
|---|---|---|---|---|---|---|
| M-01 | `src/MandateAccount.sol:115` | `usdc_ == address(0) \|\| owner_ == address(0)` | `usdc_ == address(0) && owner_ == address(0)` | Test gap | Killed | `test_mut_L115_constructorRejectsEachZeroAddressAlone` |
| M-02 | `src/MandateAccount.sol:123` | `emit AgentSet(agent_);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L123_constructorEmitsAgentSet` |
| M-03 | `src/MandateAccount.sol:145` | `navAfter > highWaterMark` | `navAfter < highWaterMark` | Test gap | Killed | `test_mut_L145_executeRaisesHwmOnGain`, `test_mut_L145_executeNeverLowersHwmOnLoss` |
| M-04 | `src/MandateAccount.sol:146` | `emit Executed(target, sel, navBefore, navAfter);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L146_executeEmitsExecuted` |
| M-05 | `src/MandateAccount.sol:165` | `emit Note(tag, contentHash, uri);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L165_noteEmitsNote` |
| M-06 | `src/MandateAccount.sol:187` | `Venue storage v` | `Venue memory v` | Equivalent mutant | Survives (equivalent) | None possible: `v` is only read in the loop, so a memory copy behaves the same (gas only) |
| M-07 | `src/MandateAccount.sol:195` | `Limits memory l` | `Limits storage l` | Equivalent mutant | Survives (equivalent) | None possible: `l` is only read, so a storage pointer behaves the same (gas only) |
| M-08 | `src/MandateAccount.sol:197` | `dep > deployedBefore` | `dep < deployedBefore` | Test gap | Killed | `test_mut_L197_deployedCapBreachFreezesAndRollsBack`, `test_mut_L197_deployedAtCapIsAllowed` |
| M-09 | `src/MandateAccount.sol:214` | `emit Checkpoint(nav_, highWaterMark, dep);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L214_pokeEmitsCheckpoint` |
| M-10 | `src/MandateAccount.sol:219` | `function deposit(uint256 amount) external onlyOwner nonReentrant` | `function deposit(uint256 amount) external onlyOwner` | Test gap | Killed | `test_mut_L219_ownerCannotReenterDeposit` |
| M-11 | `src/MandateAccount.sol:222` | `emit Deposited(amount, highWaterMark);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L222_depositEmitsDeposited` |
| M-12 | `src/MandateAccount.sol:226` | `function withdraw(uint256 amount, address to) external onlyOwner no...` | `function withdraw(uint256 amount, address to) external onlyOwner` | Test gap | Killed | `test_mut_L226_ownerCannotReenterWithdraw` |
| M-13 | `src/MandateAccount.sol:233` | `emit Withdrawn(to, amount, highWaterMark);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L233_withdrawEmitsWithdrawn` |
| M-14 | `src/MandateAccount.sol:241` | `nonReentrant` | `(statement removed)` | Test gap | Killed | `test_mut_L241_ownerCannotReenterOwnerExecute` |
| M-15 | `src/MandateAccount.sol:249` | `function freeze() external onlyOwner` | `function freeze() external` | Test gap | Killed | `test_mut_L249_onlyOwnerCanFreeze` |
| M-16 | `src/MandateAccount.sol:252` | `emit Frozen(R_OWNER);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L252_freezeEmitsFrozenOwner` |
| M-17 | `src/MandateAccount.sol:261` | `emit Unfrozen(nav_);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L261_unfreezeEmitsUnfrozen` |
| M-18 | `src/MandateAccount.sol:267` | `emit Checkpoint(nav_, nav_, dep);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L267_resetHwmEmitsCheckpoint` |
| M-19 | `src/MandateAccount.sol:272` | `emit AgentSet(agent_);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L272_setAgentEmitsAgentSet` |
| M-20 | `src/MandateAccount.sol:280` | `venue == address(0) \|\| venue == address(usdc) \|\| venue == addre...` | `venue == address(0) && venue == address(usdc) && venue == address(t...` | Test gap | Killed | `test_mut_L280_setVenueRejectsZeroUsdcAndSelf` |
| M-21 | `src/MandateAccount.sol:295` | `emit VenueSet(venue, active, cap, address(v.valuer));` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L295_setVenueEmitsVenueSet` |
| M-22 | `src/MandateAccount.sol:304` | `emit RuleSet(target, selector, allowed, selfArgMask);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L304_setRuleEmitsRuleSet` |
| M-23 | `src/MandateAccount.sol:322` | `BPS - limits.maxDrawdownBps` | `BPS + limits.maxDrawdownBps` | Test gap | Killed | `test_mut_L322_drawdownFloorValue` |
| M-24 | `src/MandateAccount.sol:322` | `highWaterMark * (BPS - limits.maxDrawdownBps)` | `highWaterMark / (BPS - limits.maxDrawdownBps)` | Test gap | Killed | `test_mut_L322_drawdownFloorValue` |
| M-25 | `src/MandateAccount.sol:322` | `(highWaterMark * (BPS - limits.maxDrawdownBps)) / BPS` | `(highWaterMark * (BPS - limits.maxDrawdownBps)) * BPS` | Test gap | Killed | `test_mut_L322_drawdownFloorValue` |
| M-26 | `src/MandateAccount.sol:332` | `data.length < 68` | `data.length > 68` | Test gap | Killed | `test_mut_L332_shortApproveIsBadApprove`, `test_mut_L332_approveWithTrailingBytesStillChecked`, `test_mut_L332_transferToActiveVenueIsBadApprove`, `test_mut_L332_transferFromIsBadApprove` |
| M-27 | `src/MandateAccount.sol:332` | `sel != IERC20.approve.selector \|\| data.length < 68` | `sel != IERC20.approve.selector && data.length < 68` | Test gap | Killed | `test_mut_L332_shortApproveIsBadApprove`, `test_mut_L332_approveWithTrailingBytesStillChecked`, `test_mut_L332_transferToActiveVenueIsBadApprove`, `test_mut_L332_transferFromIsBadApprove` |
| M-28 | `src/MandateAccount.sol:338` | `Venue storage v` | `Venue memory v` | Equivalent mutant | Survives (equivalent) | None possible: `v` is only read (gas only) |
| M-29 | `src/MandateAccount.sol:344` | `Rule memory r` | `Rule storage r` | Equivalent mutant | Survives (equivalent) | None possible: `r` is only read (gas only) |
| M-30 | `src/MandateAccount.sol:350` | `i + 1` | `i - 1` | Test gap | Killed | `test_mut_L350_shortCalldataForGuardedArgIsBadArg` |
| M-31 | `src/MandateAccount.sol:350` | `32 * (i + 1)` | `32 / (i + 1)` | Test gap | Killed | `test_mut_L350_shortCalldataForGuardedArgIsBadArg` |
| M-32 | `src/MandateAccount.sol:371` | `emit Frozen(reason);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L371_breachEmitsFrozenWithReason` |
| M-33 | `src/MandateAccount.sol:385` | `l.maxDrawdownBps > BPS \|\| l.maxLossPerCallBps > BPS \|\| l.expiry...` | `l.maxDrawdownBps > BPS && l.maxLossPerCallBps > BPS && l.expiry <= ...` | Test gap | Killed | `test_mut_L385_eachBadLimitRejectedAlone` |
| M-34 | `src/MandateAccount.sol:387` | `emit LimitsSet(l);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_L387_setLimitsEmitsLimitsSet` |
| M-35 | `src/MandateFactory.sol:34` | `emit MandateCreated(msg.sender, agent, m, limits);` | `(statement removed)` | Test gap (event) | Killed | `test_mut_FactoryL34_createEmitsMandateCreated` |

M-10, M-12 and M-14 (the reentrancy guard on `deposit`, `withdraw` and `ownerExecute`) are only reachable when the owner is a contract that calls back into its own account, since all three are `onlyOwner`. The existing tests used a venue as the attacker, which `onlyOwner` stops first. The new tests use a contract owner.


### 3.3 Score per file

| File | Mutants | Killed before | Killed now | Score now |
|---|---|---|---|---|
| `src/MandateAccount.sol` | 130 | 96 | 126 | 97% |
| `src/MandateFactory.sol` | 3 | 2 | 3 | 100% |
| `src/valuers/ERC4626Valuer.sol` | 2 | 2 | 2 | 100% |
| `src/valuers/BalanceValuer.sol` | 1 | 1 | 1 | 100% |
| Total | 136 | 101 | 132 | 97% |

## 4. How to reproduce

```
git checkout olympix-response
git submodule update --init
forge test
```

Expected: 121 passed, 0 failed.

| Suite | Tests |
|---|---|
| `test/MandateAccount.t.sol` | 24 |
| `test/OlympixFindings.t.sol` | 14 |
| `test/ReviewFindings.t.sol` | 25 |
| `test/MutationGaps.t.sol` | 32 |
| `test/BugPoCerFindings.t.sol` | 26 |
