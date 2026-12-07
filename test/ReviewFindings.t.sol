// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {MandateAccount} from "../src/MandateAccount.sol";
import {IValuer} from "../src/interfaces/IValuer.sol";
import {MandateFactory} from "../src/MandateFactory.sol";
import {ERC4626Valuer} from "../src/valuers/ERC4626Valuer.sol";
import {BalanceValuer} from "../src/valuers/BalanceValuer.sol";
import {MockUSDC, MockVault, ToggleValuer, SpoofValuer, ReentrantVenue, PanicValuer} from "./mocks/Mocks.sol";

/// One or more tests per finding in OLYMPIX_SUBMISSION.md (names carry the finding ID).
/// Fixed findings assert the fix; Open / Accepted-risk findings assert today's behavior so
/// the risk is reproducible; False-positive findings assert the property that makes them false.
contract ReviewFindingsTest is Test {
    MockUSDC usdc;
    MockVault vault;
    MockVault other;
    MandateFactory factory;
    MandateAccount m;
    ERC4626Valuer valuer;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address attacker = makeAddr("attacker");
    address eoa = makeAddr("codelessAddress");

    uint256 constant ONE = 1e6;
    bytes4 constant DEPOSIT = bytes4(keccak256("deposit(uint256,address)"));

    function _limits() internal view returns (MandateAccount.Limits memory) {
        return MandateAccount.Limits({
            maxDeployed: uint128(800 * ONE),
            maxDrawdownBps: 500,
            maxLossPerCallBps: 10,
            expiry: uint64(block.timestamp + 30 days)
        });
    }

    function setUp() public {
        usdc = new MockUSDC();
        vault = new MockVault(usdc);
        other = new MockVault(usdc);
        factory = new MandateFactory(address(usdc));
        valuer = new ERC4626Valuer(address(vault), address(usdc));

        vm.startPrank(owner);
        m = MandateAccount(payable(factory.create(agent, _limits())));
        m.setVenue(address(vault), true, uint128(600 * ONE), address(valuer));
        m.setRule(address(vault), DEPOSIT, true, 0x02);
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

    /// Adds an inactive venue whose valuer can be switched to revert.
    function _brokenValuerVenue() internal returns (ToggleValuer tv) {
        tv = new ToggleValuer(address(new ERC4626Valuer(address(other), address(usdc))));
        vm.prank(owner);
        m.setVenue(address(other), false, 0, address(tv));
        tv.setBroken(true);
    }

    // ── F-01 (Open): a failing valuer also blocks unfreeze and resetHighWaterMark ──
    function test_F01_brokenValuerBlocksUnfreezeAndReset_freezeStillWorks() public {
        _brokenValuerVenue();
        vm.startPrank(owner);
        m.freeze(); // needs no valuation: the owner can always stop the agent
        assertTrue(m.frozen());
        vm.expectRevert();
        m.unfreeze();
        vm.expectRevert();
        m.resetHighWaterMark();
        vm.stopPrank();
        assertTrue(m.frozen());
    }

    // ── F-02 (Fixed): addresses that are not contracts are rejected ──
    function test_F02_factoryRejectsCodelessUsdc() public {
        vm.expectRevert(MandateFactory.NotAContract.selector);
        new MandateFactory(eoa);
    }

    function test_F02_accountRejectsCodelessUsdc() public {
        MandateAccount.Limits memory l = _limits();
        vm.expectRevert(MandateAccount.NotAContract.selector);
        new MandateAccount(eoa, owner, agent, l);
    }

    function test_F02_setVenueRejectsCodelessValuer() public {
        vm.startPrank(owner);
        vm.expectRevert(MandateAccount.NotAContract.selector);
        m.setVenue(address(other), true, 1, eoa); // new venue
        vm.expectRevert(MandateAccount.NotAContract.selector);
        m.setVenue(address(vault), true, 1, eoa); // valuer swap on an existing venue
        vm.stopPrank();
        assertEq(m.venueList().length, 1);
        (,, IValuer current) = m.venues(address(vault));
        assertEq(address(current), address(valuer), "valuer unchanged");
    }

    function test_F02_valuersRejectCodelessAddresses() public {
        vm.expectRevert(BalanceValuer.NotAContract.selector);
        new BalanceValuer(eoa);
        vm.expectRevert(BalanceValuer.NotAContract.selector);
        new BalanceValuer(address(0));
        vm.expectRevert(ERC4626Valuer.NotAContract.selector);
        new ERC4626Valuer(eoa, address(usdc));
        // valid inputs still deploy and value correctly
        BalanceValuer bv = new BalanceValuer(address(usdc));
        usdc.mint(attacker, 7 * ONE);
        assertEq(bv.valueOf(attacker), 7 * ONE);
    }

    // ── F-03 (Open): venue allowances outlive freeze, agent change and expiry ──
    function test_F03_allowanceSurvivesFreezeAgentChangeAndExpiry() public {
        assertTrue(_approve(address(vault), 500 * ONE));
        vm.startPrank(owner);
        m.freeze();
        m.setAgent(attacker);
        vm.stopPrank();
        vm.warp(block.timestamp + 31 days);
        assertEq(usdc.allowance(address(m), address(vault)), 500 * ONE, "allowance not revoked");
        // an allowlisted venue can still pull without any pre/post check
        vm.prank(address(vault));
        usdc.transferFrom(address(m), attacker, 500 * ONE);
        assertEq(usdc.balanceOf(attacker), 500 * ONE);
        assertEq(m.nav(), 500 * ONE);
    }

    // ── F-04 (Open): the factory's agent index goes stale after setAgent ──
    function test_F04_agentIndexStaleAfterSetAgent() public {
        vm.prank(owner);
        m.setAgent(attacker);
        assertEq(factory.mandatesRunBy(agent).length, 1, "old agent still listed");
        assertEq(factory.mandatesRunBy(attacker).length, 0, "new agent not listed");
    }

    // ── F-06 (Fixed): approve spender word with dirty upper bits is rejected ──
    function test_F06_dirtySpenderWordIsBadApprove() public {
        bytes32 dirty = bytes32(uint256(uint160(address(vault))) | (uint256(1) << 200));
        bytes memory data = abi.encodePacked(usdc.approve.selector, dirty, uint256(100 * ONE));
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_BAD_APPROVE(), address(usdc), usdc.approve.selector);
        vm.prank(agent);
        assertFalse(m.execute(address(usdc), data));
        assertTrue(m.frozen());
        assertEq(usdc.allowance(address(m), address(vault)), 0);
    }

    function test_F06_cleanSpenderWordStillApproves() public {
        assertTrue(_approve(address(vault), 100 * ONE));
        assertEq(usdc.allowance(address(m), address(vault)), 100 * ONE);
    }

    // ── F-11 (Accepted risk): maxLossPerCallBps = 0 + vault rounding makes honest deposits breach ──
    function test_F11_zeroLossBpsPlusRoundingBreaches_tenBpsDoesNot() public {
        vm.prank(owner);
        m.setLimits(MandateAccount.Limits(uint128(800 * ONE), 500, 0, uint64(block.timestamp + 30 days)));
        // a second shareholder and an odd yield make the share price a non-integer
        usdc.mint(attacker, 1_000 * ONE);
        vm.startPrank(attacker);
        usdc.approve(address(vault), type(uint256).max);
        vault.deposit(1_000 * ONE, attacker);
        vm.stopPrank();
        vault.simulateYield(333_333);
        _approve(address(vault), 600 * ONE);

        uint256 breaches;
        for (uint256 a = 1_000_001; a < 1_000_041; ++a) {
            uint256 s = vm.snapshotState();
            if (!_deposit(a)) {
                assertTrue(m.frozen());
                ++breaches;
            }
            vm.revertToState(s);
        }
        assertGt(breaches, 0, "rounding loss of a few wei trips a 0 bps limit");

        vm.prank(owner);
        m.setLimits(_limits()); // 10 bps
        for (uint256 a = 1_000_001; a < 1_000_041; ++a) {
            uint256 s = vm.snapshotState();
            assertTrue(_deposit(a));
            vm.revertToState(s);
        }
    }

    // ── F-13 (Accepted risk): USDC sent straight to the account does not raise the HWM ──
    function test_F13_directTransferDoesNotRaiseHwm_pokeDoes() public {
        usdc.mint(address(m), 100 * ONE);
        assertEq(m.highWaterMark(), 1_000 * ONE);
        assertEq(m.nav(), 1_100 * ONE);
        m.poke();
        assertEq(m.highWaterMark(), 1_100 * ONE);
    }

    function test_F13_unfundedHwmLeavesDrawdownFloorAtZero() public {
        vm.prank(owner);
        MandateAccount fresh = MandateAccount(payable(factory.create(agent, _limits())));
        usdc.mint(address(fresh), 1_000 * ONE); // funded without deposit()
        assertEq(fresh.nav(), 1_000 * ONE);
        assertEq(fresh.drawdownFloor(), 0, "no drawdown protection until the HWM is raised");
    }

    // ── F-16 / F-18 / F-19 (False positives): a venue cannot re-enter the account mid-execute ──
    function _reenter(bytes memory payload, bytes memory innerRevert) internal {
        ReentrantVenue rv = new ReentrantVenue();
        SpoofValuer zero = new SpoofValuer(); // unarmed: always values at 0
        vm.startPrank(owner);
        m.setVenue(address(rv), true, uint128(100 * ONE), address(zero));
        m.setRule(address(rv), DEPOSIT, true, 0);
        vm.stopPrank();
        rv.arm(address(m), payload);

        vm.recordLogs();
        vm.prank(agent);
        assertFalse(m.execute(address(rv), abi.encodeWithSelector(DEPOSIT, 1, address(m))));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].topics[0], keccak256("CallReverted(address,bytes4,bytes)"));
        bytes memory err = abi.decode(logs[0].data, (bytes));
        assertEq(err, abi.encodeWithSelector(MandateAccount.VenueCallFailed.selector, innerRevert));
        assertFalse(m.frozen(), "a venue revert is not a breach");
        assertEq(m.nav(), 1_000 * ONE);
    }

    function test_F16_venueCannotReenterPoke() public {
        _reenter(abi.encodeCall(m.poke, ()), abi.encodeWithSelector(MandateAccount.Reentrancy.selector));
    }

    function test_F18_venueCannotReenterExecute() public {
        bytes memory inner = abi.encodeWithSelector(DEPOSIT, 1, address(m));
        _reenter(
            abi.encodeCall(m.execute, (address(vault), inner)),
            abi.encodeWithSelector(MandateAccount.Reentrancy.selector)
        );
    }

    function test_F16_venueCannotCallRunDirectly() public {
        _reenter(
            abi.encodeCall(m.__run, (address(vault), "")), abi.encodeWithSelector(MandateAccount.NotSelf.selector)
        );
    }

    function test_F19_venueCannotReenterDeposit() public {
        _reenter(
            abi.encodeCall(m.deposit, (1)), abi.encodeWithSelector(MandateAccount.NotOwner.selector)
        );
    }

    function test_F19_venueCannotReenterWithdraw() public {
        _reenter(
            abi.encodeCall(m.withdraw, (1, attacker)), abi.encodeWithSelector(MandateAccount.NotOwner.selector)
        );
    }

    // ── F-17 (False positive): the `navBefore == 0` branch only prevents division by zero ──
    function test_F17_withdrawOnEmptyAccountDoesNotRevert() public {
        vm.startPrank(owner);
        MandateAccount fresh = MandateAccount(payable(factory.create(agent, _limits())));
        fresh.withdraw(0, owner);
        vm.stopPrank();
        assertEq(fresh.highWaterMark(), 0);
    }

    // ── F-20 (Accepted risk): a zero agent disables the agent entirely ──
    function test_F20_zeroAgentCannotAct() public {
        vm.prank(owner);
        MandateAccount z = MandateAccount(payable(factory.create(address(0), _limits())));
        vm.prank(agent);
        vm.expectRevert(MandateAccount.NotAgent.selector);
        z.execute(address(usdc), "");
        vm.prank(owner);
        z.setAgent(agent); // owner can enable it later
        assertEq(z.agent(), agent);
    }

    // ── F-21 (False positive): a zero `target` can never reach the low-level call ──
    function test_F21_zeroTargetIsPolicyBreach() public {
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_NOT_ALLOWED(), address(0), DEPOSIT);
        vm.prank(agent);
        assertFalse(m.execute(address(0), abi.encodeWithSelector(DEPOSIT, 1, address(m))));
        assertTrue(m.frozen());
    }

    // ── F-23 (Accepted risk): expiry is an exact `>=` boundary, no tolerance ──
    function test_F23_expiryBoundary() public {
        (,,, uint64 expiry) = m.limits();
        vm.warp(expiry - 1);
        assertTrue(_approve(address(vault), 1));
        vm.warp(expiry);
        vm.prank(agent);
        vm.expectRevert(MandateAccount.MandateExpired.selector);
        m.execute(address(usdc), abi.encodeWithSelector(usdc.approve.selector, address(vault), 1));
    }

    // ── F-25 (Accepted risk): the owner's low-level call always surfaces a failure ──
    function test_F25_ownerExecuteFailureBubbles() public {
        vm.prank(owner);
        vm.expectRevert(
            abi.encodeWithSelector(
                MandateAccount.VenueCallFailed.selector, abi.encodeWithSignature("Error(string)", "owner")
            )
        );
        m.ownerExecute(address(vault), 0, abi.encodeWithSignature("redeem(uint256,address,address)", 1, owner, attacker));
    }

    // ── F-28 (False positive): a 36-byte revert that is not PolicyBreach never reads as a breach ──
    function test_F28_nonPolicyBreachErrorIsNotAFreeze() public {
        PanicValuer pv = new PanicValuer();
        vm.prank(owner);
        m.setVenue(address(other), false, 0, address(pv));
        _approve(address(vault), 100 * ONE);
        pv.arm();
        vm.recordLogs();
        assertFalse(_deposit(100 * ONE));
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs[logs.length - 1].topics[0], keccak256("CallReverted(address,bytes4,bytes)"));
        assertFalse(m.frozen(), "a Panic(0x11) from a valuer is a plain revert, not a breach");
        assertEq(usdc.balanceOf(address(m)), 1_000 * ONE, "call rolled back"); // m.nav() itself reverts while armed
    }

    // ── F-29 (Fixed): an active venue must be a contract; deactivation works for any address ──
    function test_F29_setVenueRejectsCodelessActiveVenue() public {
        vm.startPrank(owner);
        vm.expectRevert(MandateAccount.NotAContract.selector);
        m.setVenue(eoa, true, 1, address(valuer));
        assertEq(m.venueList().length, 1);
        // an already-registered venue can still be deactivated even if its address were codeless
        m.setVenue(address(vault), false, 0, address(0));
        vm.stopPrank();
    }

    function test_F29_codelessVenueCannotMakeExecuteReportSuccess() public {
        vm.prank(owner);
        vm.expectRevert(MandateAccount.NotAContract.selector);
        m.setVenue(eoa, true, uint128(1), address(valuer));
        vm.prank(agent);
        assertFalse(m.execute(eoa, abi.encodeWithSelector(DEPOSIT, 1, address(m))), "unlisted address is blocked");
        assertTrue(m.frozen());
    }
}
