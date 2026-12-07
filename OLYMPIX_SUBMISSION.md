# Mandate — Olympix pre-audit submission

## 1. Summary

| Field | Value |
|---|---|
| Project | Mandate (github.com/Makabeez/mandate), AI-agent USDC accounts with on-chain limits on Arc |
| Commit reviewed | `e689ddc` (main) |
| Date | 2026-12-07 |
| Review level | Max: Critical, High, Medium, Low (+ Informational) |
| Solidity compiler | 0.8.30 (`foundry.toml`: evm_version cancun, optimizer on, 200 runs) |
| Tooling | Slither 0.11.6 (102 detectors), Foundry forge 1.5.1-stable |
| Result | 0 Critical, 0 High, 2 Medium, 4 Low, 22 Informational (28 total). 6 Fixed, 3 Open, 14 Accepted risk, 5 False positive |

Line numbers in this document refer to the files **after** the fixes.

### Reviewed files

| Path | SHA-256 before review | SHA-256 after fixes |
|---|---|---|
| `src/MandateAccount.sol` | `c775a5f853bed4a5f6adb6c3bc2b84bd7c8378d16d4efec127b0300eabc10b50` | `f68642be8e79284ef78e3541e411326856f1827c3407dec14249fd65290988c9` |
| `src/MandateFactory.sol` | `19642db84cc3f52a753a064c6811e2035d199e8e4328fde8848b5706fea46ede` | `8f6bf1274e36b06e1510dfbc0b40113ffa8b1b8794b907356cacbc0eb6d06ef6` |
| `src/valuers/ERC4626Valuer.sol` | `f621340dbe3dfed39071cc64f279d7ecccac88d66bcf0b813ed1016a0d0a8f64` | `f621340dbe3dfed39071cc64f279d7ecccac88d66bcf0b813ed1016a0d0a8f64` (unchanged) |
| `src/valuers/BalanceValuer.sol` | `0f2cb4e4d508b9e443cb9540f607955099a9189a4459ed8419b6ad6a663e9ec8` | `0f2cb4e4d508b9e443cb9540f607955099a9189a4459ed8419b6ad6a663e9ec8` (unchanged) |
| `src/interfaces/IValuer.sol` | `d929ba1c39970da1498ece598778d69aee00eaa23ac721b1a634dc5f5a4af249` | `d929ba1c39970da1498ece598778d69aee00eaa23ac721b1a634dc5f5a4af249` (unchanged) |
| `src/interfaces/IERC20.sol` | `fd2093857ec672cbeda4c276a287f4015201ab574feef714583a9dd1301cabe8` | `fd2093857ec672cbeda4c276a287f4015201ab574feef714583a9dd1301cabe8` (unchanged) |

### Behavior changes made by the fixes

- **F-01:** when `__run` fails with empty revert data (its post-call checks did not finish: out of gas, or a valuer reverting with no data), `execute` now freezes the account with the new reason `R_GAS = "GAS"` instead of logging `CallReverted`. If the agent leaves too little gas for the freeze, its whole transaction reverts. Either way, a silent unfrozen `false` is no longer possible. Venue reverts are unchanged: still `CallReverted(VenueCallFailed)`, no freeze.
- **F-03:** `setVenue(venue, active=false, …)` now resets the account's USDC allowance to `venue` to 0 (new error `ApproveFailed`). Updates to an active venue leave its allowance alone.
- **F-04:** `note()` reverts with `MandateExpired` once `block.timestamp >= limits.expiry`. It still works while the account is frozen.
- **F-21:** `MandateFactory` constructor reverts with `ZeroAddress` if `usdc_ == address(0)`.
- **F-28:** `VenueSet` is now emitted before the external USDC call in `setVenue`. Nothing observable changes.
- **F-19:** explicit `= 0` initialisation. No behavior change.

**Deployment note:** the contracts live on Arc mainnet (MandateFactory `0xb3F362850E04aD6e9147698Cc1EdbcB8891f307e`, MandateAccount `0xEa08f2195ae9f29079a4cb6aFB05238949576d57`) were compiled from the **pre-fix** code (`e689ddc`). The fixes above are not on-chain. See Open items.

## 2. Findings

| ID | Severity | Source | Title | File:line | Status | Fix / reason |
|---|---|---|---|---|---|---|
| F-01 | Medium | review | The agent can avoid the breach freeze by starving `__run` of gas | `src/MandateAccount.sol:141-154` | Fixed | Empty revert data from `__run` (only possible when the post-checks did not finish, because venue reverts are wrapped in `VenueCallFailed`) now freezes with reason `GAS`. If the catch can't afford the freeze, the whole agent transaction reverts. |
| F-02 | Medium | review | `withdraw` depends on every venue's valuer; one reverting valuer blocks it | `src/MandateAccount.sol:223-231`, `:345-351` | Open | `withdraw` calls `_navAndDeployed()`, which calls every valuer, so the documented "always available" property fails. Two workarounds exist: `ownerExecute(usdc.transfer)`, or swap the valuer with `setVenue`. A real fix changes how the HWM is handled (see §4). |
| F-03 | Low | review | A deactivated venue keeps the USDC allowance the agent granted it | `src/MandateAccount.sol:276-292` | Fixed | `setVenue(…, active=false, …)` now resets the allowance to 0. |
| F-04 | Low | review | The agent can still call `note()` after expiry | `src/MandateAccount.sol:158-163` | Fixed | `note()` now enforces `limits.expiry`, matching "agent loses all rights at this timestamp". |
| F-05 | Low | review | Venue slots are permanent: 8 per account, ever | `src/MandateAccount.sol:276-284` | Open | Deactivating a venue does not free its slot, and the valuer is still called on every NAV read. Freeing slots means adding a removal feature (see §4). |
| F-06 | Low | review | A short-lived valuation spike can ratchet the HWM through `poke()`, then trip a freeze | `src/MandateAccount.sol:203-212` | Accepted risk | `poke` is permissionless and reads spot valuer prices. The worst case is a griefing freeze; funds cannot leave. The owner can unfreeze. Mitigate by allowlisting only venues whose price is hard to move. |
| F-07 | Informational | review | A valuer's revert data can fake a `PolicyBreach` reason | `src/MandateAccount.sol:363-371` | Accepted risk | Valuer reverts inside `__run` bubble up unwrapped. A 36-byte `PolicyBreach(x)` freezes the account with a misleading reason. Only the owner sets valuers, so they are trusted. |
| F-08 | Informational | review | `ERC4626Valuer` uses `convertToAssets`, which can overstate what is actually redeemable | `src/valuers/ERC4626Valuer.sol:24` | Accepted risk | The value ignores withdrawal fees and liquidity limits. It is kept on purpose so NAV stays stable; noted in the docs. |
| F-09 | Informational | review | `selfArgMask` checks only the first 8 static ABI words | `src/MandateAccount.sol:336-342` | Accepted risk | Dynamic or packed recipient arguments are not checked. The owner must allowlist only selectors whose recipient is a static word. |
| F-10 | Informational | review | `maxLossPerCallBps = 0` plus ERC-4626 rounding makes in-policy deposits breach | `src/MandateAccount.sol:195`, `:374` | Accepted risk | Losing 1 wei to rounding counts as a loss. Configuration guidance: use ≥ 1 bps. |
| F-11 | Informational | review | Moving funds out through `ownerExecute` skips HWM scaling, so the next `poke` freezes | `src/MandateAccount.sol:235-244` | Accepted risk | Documented on purpose (NatSpec: use `resetHighWaterMark`). |
| F-12 | Informational | review | Anyone can list a mandate under any agent address in the factory index | `src/MandateFactory.sol:25-31` | Accepted risk | Only affects the off-chain leaderboard, not funds. Indexers should check that the agent has acted. |
| F-13 | Informational | review | Unbounded return-data copy from the venue call (return bomb) | `src/MandateAccount.sol:179-180` | Accepted risk | Only costs the agent's own gas, and venues are owner-allowlisted. |
| F-14 | Informational | Slither | reentrancy-balance: `navBefore` reused after `target.call` | `src/MandateAccount.sol:177,195` | False positive | The snapshot is intentional: it is the "before" side of the loss-per-call delta. Reentry is blocked by `nonReentrant` and by `__run`'s `msg.sender == this` check. |
| F-15 | Informational | Slither | incorrect-equality: `navBefore == 0` | `src/MandateAccount.sol:229` | False positive | Guards against division by zero; it is not used to decide anything. |
| F-16 | Informational | Slither | reentrancy-no-eth: `frozen` written after `this.__run` | `src/MandateAccount.sol:141-154` | False positive | The self-call is to the same contract. `execute`/`poke` hold the lock, and `freeze`/`unfreeze` are owner-only. |
| F-17 | Informational | Slither | reentrancy-benign in `deposit`, `execute`, `withdraw` | `src/MandateAccount.sol:216-220`, `:142`, `:229` | False positive | All three are `nonReentrant` and only call trusted USDC or the contract itself. |
| F-18 | Informational | Slither | calls-loop: valuer calls in loops | `src/MandateAccount.sol:174,185,348` | Accepted risk | Bounded by `MAX_VENUES = 8`. Liveness risk tracked as F-02. |
| F-19 | Informational | Slither | uninitialized-local: `dep`, `deployedBefore` | `src/MandateAccount.sol:172,182` | Fixed | Explicit `= 0`. |
| F-20 | Informational | Slither | missing-zero-check: `agent_` in the constructor and `setAgent` | `src/MandateAccount.sol:118,268` | Accepted risk | Intended: a zero agent disables the agent. |
| F-21 | Informational | Slither | missing-zero-check: `usdc_` in the `MandateFactory` constructor | `src/MandateFactory.sol:19-23` | Fixed | Reverts with `ZeroAddress`. |
| F-22 | Informational | Slither | missing-zero-check: `target` in `__run` and `ownerExecute` | `src/MandateAccount.sol:179,241` | False positive | `__run` targets must be active venues (`setVenue` rejects zero). `ownerExecute` is the owner's unrestricted escape hatch. |
| F-23 | Informational | Slither | timestamp comparisons (expiry) | `src/MandateAccount.sol:131,161,374` | Accepted risk | Expiry works at day scale, so validator timestamp drift doesn't matter. |
| F-24 | Informational | Slither | inline assembly in `_policyReason` | `src/MandateAccount.sol:363-371` | Accepted risk | Reviewed: reads selector and word 1 of a 36-byte buffer only after a length check. Correct. |
| F-25 | Informational | Slither | low-level calls | `src/MandateAccount.sol:179,241` | Accepted risk | Required by the design (generic venue calls and the escape hatch). Success is always checked. |
| F-26 | Informational | Slither | naming: `__run` is not mixedCase | `src/MandateAccount.sol:167` | Accepted risk | The name deliberately marks an internal-only entry point. |
| F-27 | Informational | Slither | immutable-states: `owner` could be `immutable` | `src/MandateAccount.sol:58` | Open | There is no ownership transfer, so `owner` never changes. Decide between making it immutable and adding a two-step transfer (needed for a Safe owner). |
| F-28 | Informational | Slither (re-run) | reentrancy-events/benign in `setVenue`, introduced by the F-03 fix | `src/MandateAccount.sol:287-291` | Fixed | `VenueSet` is now emitted before the USDC `approve` call (checks-effects-interactions). |

## 3. Tests

**Command** (from the repo root, default profile, fuzz runs = 512):

```
forge test
```

**Result:** 38 passed, 0 failed, 0 skipped (2 suites).

**Test files**

- `test/MandateAccount.t.sol`: existing suite, 24 tests, unchanged. Regression check for all fixes.
- `test/OlympixFindings.t.sol`: new suite, 14 tests, one or more per finding.
- `test/mocks/Mocks.sol`: mocks extended with `ToggleValuer` (F-02), `SpoofValuer` (F-07) and `MockVault.setGasBurn` (F-01, simulates a gas-heavy production vault deposit). The default behavior of the existing mocks is unchanged.

| Test | Finding IDs | What it shows |
|---|---|---|
| `test_F01_outOfGasNoLongerDodgesFreeze` | F-01 | Sweeps 1,600 gas limits on a breaching call through a 300k-gas venue. Every outcome is a freeze, a full revert, or a venue revert (`VenueCallFailed`); never `false` with empty data and no freeze. Against the pre-fix code, the same sweep found the dodge |
| `test_F01_emptyRevertValuerFreezesWithGasReason` | F-01 | A valuer reverting with no data during an agent call freezes with `Breach("GAS")` (the trade-off of the fix) |
| `test_F02_brokenValuerBlocksWithdraw_workaroundsWork` | F-02, F-18 | Reverting valuer → `withdraw` reverts; `ownerExecute` transfer and valuer swap both recover funds |
| `test_F03_deactivateVenueRevokesAllowance` | F-03, F-28 | Allowance goes to 0 on deactivation |
| `test_F03_activeVenueUpdateKeepsAllowance` | F-03 | Updating an active venue does not touch the allowance |
| `test_F03_revokedVenueCannotPull` | F-03 | A deactivated venue can no longer `transferFrom` the account |
| `test_F04_noteWorksBeforeExpiry` | F-04 | `note` works before expiry |
| `test_F04_noteRevertsAfterExpiry` | F-04, F-23 | `note` reverts `MandateExpired` at expiry |
| `test_F05_venueSlotsNeverFreed` | F-05 | 9th venue reverts `TooManyVenues` even after a deactivation |
| `test_F06_transientSpikeRatchetsHwmThenFreezes` | F-06 | Permissionless `poke` ratchets the HWM on a spike, then freezes when it unwinds |
| `test_F07_valuerCanSpoofBreachReason` | F-07 | Valuer revert data produces a `Breach("DRAWDOWN")` event |
| `test_F11_ownerExecuteTransferThenPokeFreezes` | F-11 | Raw transfer out → `poke` freezes; `unfreeze` rebases the HWM |
| `test_F12_factoryIndexSpoofable` | F-12 | A third party adds an entry to `mandatesRunBy(agent)` |
| `test_F21_factoryRejectsZeroUsdc` | F-21 | Factory constructor reverts `ZeroAddress` |
| `MandateAccount.t.sol` (24 tests incl. 2 fuzz) | F-14, F-16, F-17, F-19, F-22, F-24 | Existing theft, limit, reentrancy-guard and access-control tests still pass after the fixes (regression check) |

## 4. Open items

**F-02: Medium. `withdraw` can be blocked by a broken valuer.**
Risk in plain terms: if any venue's valuer reverts (paused vault, upgraded contract), the normal `withdraw` reverts. Funds are not locked: the owner can still use `ownerExecute(usdc.transfer)` or swap in a working valuer.
Decision needed. Either compute NAV with per-valuer `try/catch` in `withdraw` and define how the HWM scales when a valuer fails (for example, skip scaling and freeze), or keep the current behavior and document the workarounds.

**F-05: Low. Venue slots cannot be freed.**
Risk in plain terms: after 8 venues the account cannot add more, and every stale valuer is still called on every NAV read. That adds gas and makes F-02 more likely.
Decision needed: add a `removeVenue` that requires zero exposure and zero allowance, or deploy a new account when this limit is reached.

**F-27: Informational. `owner` can never change.**
Risk in plain terms: a lost owner key means the account can never be operated or withdrawn from again. It also blocks the planned "Safe as owner" step for existing accounts.
Decision needed: make `owner` immutable (gas, matches today's behavior), or add a two-step `transferOwnership`/`acceptOwnership`.

**Deployment of the fixes.**
The on-chain MandateFactory and MandateAccount are the pre-fix build. F-01, F-03 and F-04 still apply to the live account.
Decision needed: redeploy the factory and create a new mandate from the fixed code, or keep the live deployment. In the meantime, before deactivating a venue on the live account, run `ownerExecute(usdc, 0, approve(venue, 0))`.

## 5. Audit Provenance

| Field | Value |
|---|---|
| Reviewer | Claude (Anthropic, model `claude-opus-5-5`), run from a claude.ai session at the request of the repo owner. **Not run in Arc Studio.** |
| Manual review | Line-by-line review of all 6 in-scope files at the Critical/High/Medium/Low level |
| Static analysis | Slither 0.11.6, `slither . --filter-paths "lib/\|test/\|script/"`: 28 results before the fixes, 26 after (F-19 and F-21 resolved; F-28 raised by a re-run and resolved; the F-01 fix raised nothing new) |
| Tests | Foundry forge 1.5.1-stable, `forge test`: 38/38 passing (24 existing + 14 new) |
| Source | github.com/Makabeez/mandate @ `e689ddc` |
| Scope excluded | `test/`, `script/`, `lib/`, `broadcast/`, `agent/`, `app/`, `aomi/` |
| Date | 2026-12-07 |
