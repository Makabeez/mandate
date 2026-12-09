// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {MandateAccount} from "../src/MandateAccount.sol";
import {MandateFactory} from "../src/MandateFactory.sol";
import {ERC4626Valuer} from "../src/valuers/ERC4626Valuer.sol";
import {MockUSDC, MockVault, ToggleValuer, SpoofValuer} from "./mocks/Mocks.sol";

/// Pre-existing suite from an earlier manual review, kept as-is except for names/comments:
/// tests are renamed to the finding IDs of the current OLYMPIX_SUBMISSION.md.
/// `test_regress_*` tests guard fixes that were already in the code before this review
/// (they correspond to no finding in the current report). New tests live in ReviewFindings.t.sol.
contract OlympixFindingsTest is Test {
    MockUSDC usdc;
    MockVault vault;
    MockVault other;
    MandateFactory factory;
    MandateAccount m;
    ERC4626Valuer valuer;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address attacker = makeAddr("attacker");

    uint256 constant ONE = 1e6;
    bytes4 constant DEPOSIT = bytes4(keccak256("deposit(uint256,address)"));
    bytes4 constant REDEEM = bytes4(keccak256("redeem(uint256,address,address)"));

    function setUp() public {
        usdc = new MockUSDC();
        vault = new MockVault(usdc);
        other = new MockVault(usdc);
        factory = new MandateFactory(address(usdc));
        valuer = new ERC4626Valuer(address(vault), address(usdc));

        MandateAccount.Limits memory l = MandateAccount.Limits({
            maxDeployed: uint128(800 * ONE),
            maxDrawdownBps: 500,
            maxLossPerCallBps: 10,
            expiry: uint64(block.timestamp + 30 days)
        });

        vm.startPrank(owner);
        m = MandateAccount(payable(factory.create(agent, l)));
        m.setVenue(address(vault), true, uint128(600 * ONE), address(valuer));
        m.setRule(address(vault), DEPOSIT, true, 0x02);
        m.setRule(address(vault), REDEEM, true, 0x06);
        usdc.mint(owner, 1_000 * ONE);
        usdc.approve(address(m), type(uint256).max);
        m.deposit(1_000 * ONE);
        vm.stopPrank();
    }

    function _approve(address spender, uint256 amt) internal returns (bool) {
        vm.prank(agent);
        return m.execute(address(usdc), abi.encodeWithSelector(usdc.approve.selector, spender, amt));
    }

    function _deposit(uint256 amt) internal returns (bool) {
        vm.prank(agent);
        return m.execute(address(vault), abi.encodeWithSelector(DEPOSIT, amt, address(m)));
    }

    // ── regression: starving __run of gas can no longer end in a silent, unfrozen failure ──
    /// Sweeps gas limits around the point where __run runs out of gas in its post-checks.
    /// (With the pre-fix code this sweep finds a gas limit returning `false`, unfrozen, empty data.)
    /// Allowed outcomes: freeze; full revert of the agent's tx; or, when the venue call itself
    /// ran out of gas (nothing executed), CallReverted(VenueCallFailed). The old dodge,
    /// `false` with empty revert data and no freeze, must never happen.
    function test_regress_outOfGasNoLongerDodgesFreeze() public {
        vault.setSkim(100); // this deposit breaches LOSS_PER_CALL
        vault.setGasBurn(300_000); // realistic cost of a production vault deposit
        _approve(address(vault), 500 * ONE);
        bytes memory call_ = abi.encodeWithSelector(DEPOSIT, 500 * ONE, address(m));
        bytes32 callRevertedSig = keccak256("CallReverted(address,bytes4,bytes)");

        uint256 venueReverts;
        uint256 fullReverts;
        uint256 freezes;
        for (uint256 g = 300_000; g < 700_000; g += 250) {
            uint256 s = vm.snapshotState();
            vm.recordLogs();
            vm.prank(agent);
            try m.execute{gas: g}(address(vault), call_) returns (bool ok) {
                assertFalse(ok, "a breaching call never succeeds");
                Vm.Log[] memory logs = vm.getRecordedLogs();
                if (!m.frozen()) {
                    // Allowed only when the venue call itself failed (nothing executed):
                    // CallReverted carrying VenueCallFailed. The old dodge (empty data) must not appear.
                    bool venueFailed;
                    for (uint256 j; j < logs.length; ++j) {
                        if (logs[j].emitter != address(m) || logs[j].topics[0] != callRevertedSig) continue;
                        bytes memory err = abi.decode(logs[j].data, (bytes));
                        assertGt(err.length, 0, "empty revert data must freeze");
                        venueFailed = bytes4(err) == MandateAccount.VenueCallFailed.selector;
                    }
                    assertTrue(venueFailed, "an unfrozen failure must be a venue revert");
                    ++venueReverts;
                } else {
                    ++freezes;
                }
                assertEq(m.nav(), 1_000 * ONE, "call rolled back");
            } catch {
                // Whole tx reverted: nothing executed. This is where the old dodge window lands now:
                // the 1/64 gas left to the catch cannot pay for the GAS freeze, so the tx runs out of gas.
                ++fullReverts;
            }
            vm.revertToState(s);
        }
        assertGt(freezes, 0, "with enough gas the breach freezes");
        assertGt(venueReverts, 0, "sweep covered the venue-out-of-gas case");
        assertGt(fullReverts, 0, "sweep covered the old dodge window, which now reverts the whole tx");
    }

    /// Trade-off of the gas-starvation fix: a valuer that reverts with no data during an agent call freezes the account.
    function test_regress_emptyRevertValuerFreezesWithGasReason() public {
        ToggleValuer tv = new ToggleValuer(address(new ERC4626Valuer(address(other), address(usdc))));
        vm.prank(owner);
        m.setVenue(address(other), false, 0, address(tv));
        tv.setBroken(true);
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_GAS(), address(usdc), usdc.approve.selector);
        assertFalse(_approve(address(vault), 100 * ONE));
        assertTrue(m.frozen());
    }

    // ── F-01 (Fixed after the Olympix scan, O-02): a broken valuer no longer blocks withdraw ──
    function test_F01_brokenValuerNoLongerBlocksWithdraw() public {
        address otherValuer = address(new ERC4626Valuer(address(other), address(usdc)));
        ToggleValuer tv = new ToggleValuer(otherValuer);
        vm.prank(owner);
        m.setVenue(address(other), false, 0, address(tv));
        tv.setBroken(true);

        vm.prank(owner);
        m.withdraw(100 * ONE, owner);
        assertEq(usdc.balanceOf(owner), 100 * ONE);
        assertEq(m.highWaterMark(), 1_000 * ONE, "mark left as is while NAV is unreadable");

        // the escape hatch still works too
        vm.prank(owner);
        m.ownerExecute(address(usdc), 0, abi.encodeWithSelector(usdc.transfer.selector, owner, 100 * ONE));
        assertEq(usdc.balanceOf(owner), 200 * ONE);

        // once the valuer is replaced the owner rebases the mark
        vm.startPrank(owner);
        m.setVenue(address(other), false, 0, address(new ToggleValuer(otherValuer)));
        m.resetHighWaterMark();
        vm.stopPrank();
        assertEq(m.highWaterMark(), 800 * ONE);
    }

    // ── F-03 (Open; deactivation case mitigated): deactivating a venue revokes its USDC allowance ──
    function test_F03_deactivateVenueRevokesAllowance() public {
        assertTrue(_approve(address(vault), 500 * ONE));
        assertEq(usdc.allowance(address(m), address(vault)), 500 * ONE);
        vm.prank(owner);
        m.setVenue(address(vault), false, uint128(600 * ONE), address(0));
        assertEq(usdc.allowance(address(m), address(vault)), 0);
    }

    function test_F03_activeVenueUpdateKeepsAllowance() public {
        assertTrue(_approve(address(vault), 500 * ONE));
        vm.prank(owner);
        m.setVenue(address(vault), true, uint128(700 * ONE), address(0));
        assertEq(usdc.allowance(address(m), address(vault)), 500 * ONE);
    }

    function test_F03_revokedVenueCannotPull() public {
        assertTrue(_approve(address(vault), 500 * ONE));
        vm.prank(owner);
        m.setVenue(address(vault), false, uint128(600 * ONE), address(0));
        // the (now untrusted) venue tries to use the old allowance
        vm.prank(address(vault));
        vm.expectRevert();
        usdc.transferFrom(address(m), attacker, 1);
    }

    // ── regression: agent loses the reasoning log at expiry ──
    function test_regress_noteWorksBeforeExpiry() public {
        vm.prank(agent);
        m.note("tag", keccak256("x"), "ipfs://x");
    }

    function test_regress_noteRevertsAfterExpiry() public {
        vm.warp(block.timestamp + 30 days);
        vm.prank(agent);
        vm.expectRevert(MandateAccount.MandateExpired.selector);
        m.note("tag", keccak256("x"), "ipfs://x");
    }

    // ── F-05 (Open): venue slots are permanent, 8 per account for life ──
    function test_F05_venueSlotsNeverFreed() public {
        vm.startPrank(owner);
        for (uint256 i; i < 7; ++i) {
            m.setVenue(address(new MockVault(usdc)), true, 1, address(valuer));
        }
        m.setVenue(address(vault), false, 0, address(0)); // deactivate does not free a slot
        address ninth = address(new MockVault(usdc));
        vm.expectRevert(MandateAccount.TooManyVenues.selector);
        m.setVenue(ninth, true, 1, address(valuer));
        vm.stopPrank();
        assertEq(m.venueList().length, 8);
    }

    // ── F-07 (Accepted risk): a transient valuation spike ratchets the HWM via poke() ──
    function test_F07_transientSpikeRatchetsHwmThenFreezes() public {
        _approve(address(vault), 600 * ONE);
        _deposit(600 * ONE);
        vault.simulateYield(100 * ONE); // transient spike (donation)
        m.poke();
        assertEq(m.highWaterMark(), 1_100 * ONE);
        vault.simulateLoss(1_430); // spike unwinds below the 5% band
        m.poke();
        assertTrue(m.frozen());
    }

    // ── F-08 (Accepted risk): a valuer's revert data can spoof a PolicyBreach reason ──
    function test_F08_valuerCanSpoofBreachReason() public {
        SpoofValuer sv = new SpoofValuer();
        vm.prank(owner);
        m.setVenue(address(other), false, 0, address(sv));
        _approve(address(vault), 100 * ONE);
        sv.arm();
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(bytes32("DRAWDOWN"), address(vault), DEPOSIT);
        assertFalse(_deposit(100 * ONE));
        assertTrue(m.frozen());
    }

    // ── F-12 (Accepted risk): moving funds via ownerExecute skips HWM scaling ──
    function test_F12_ownerExecuteTransferThenPokeFreezes() public {
        vm.prank(owner);
        m.ownerExecute(address(usdc), 0, abi.encodeWithSelector(usdc.transfer.selector, owner, 100 * ONE));
        m.poke();
        assertTrue(m.frozen());
        // documented remedy
        vm.startPrank(owner);
        m.unfreeze();
        vm.stopPrank();
        assertEq(m.highWaterMark(), 900 * ONE);
    }

    // ── F-04 (Open): anyone can index a mandate under any agent address ──
    function test_F04_factoryIndexSpoofable() public {
        MandateAccount.Limits memory l = MandateAccount.Limits({
            maxDeployed: 0, maxDrawdownBps: 0, maxLossPerCallBps: 0, expiry: uint64(block.timestamp + 1)
        });
        vm.prank(attacker);
        factory.create(agent, l);
        assertEq(factory.mandatesRunBy(agent).length, 2);
    }

    // ── regression: factory rejects a zero USDC address ──
    function test_regress_factoryRejectsZeroUsdc() public {
        vm.expectRevert(MandateFactory.ZeroAddress.selector);
        new MandateFactory(address(0));
    }
}
