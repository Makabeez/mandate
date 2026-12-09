// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test} from "forge-std/Test.sol";
import {MandateAccount} from "../src/MandateAccount.sol";
import {MandateFactory} from "../src/MandateFactory.sol";
import {ERC4626Valuer} from "../src/valuers/ERC4626Valuer.sol";
import {MockUSDC, MockVault} from "./mocks/Mocks.sol";

/// An owner that is a contract and tries to re-enter the account from inside ownerExecute.
contract ReentrantOwner {
    MandateAccount public m;
    bytes public inner;

    function bind(MandateAccount m_) external {
        m = m_;
    }

    /// outer call: account.ownerExecute(this, cb()) -> cb() -> account.<inner>
    function attack(bytes calldata inner_) external returns (bytes memory) {
        inner = inner_;
        return m.ownerExecute(address(this), 0, abi.encodeWithSelector(this.cb.selector));
    }

    function cb() external {
        (bool ok, bytes memory ret) = address(m).call(inner);
        if (!ok) {
            assembly {
                revert(add(ret, 32), mload(ret))
            }
        }
    }
}

/// Tests written from the Olympix mutation testing results (commit 776d990, 35 surviving mutants).
/// Each test names the source line(s) of the mutant(s) it kills (line numbers at 776d990).
/// Contracts are unchanged: every survivor was a test gap, not a bug.
contract MutationGapsTest is Test {
    MockUSDC usdc;
    MockVault vault;
    MockVault other;
    MandateFactory factory;
    MandateAccount m;
    ERC4626Valuer valuer;
    ERC4626Valuer otherValuer;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address attacker = makeAddr("attacker");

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
        otherValuer = new ERC4626Valuer(address(other), address(usdc));

        vm.startPrank(owner);
        m = MandateAccount(payable(factory.create(agent, _limits())));
        m.setVenue(address(vault), true, uint128(600 * ONE), address(valuer));
        m.setRule(address(vault), DEPOSIT, true, 0x02);
        usdc.mint(owner, 2_000 * ONE);
        usdc.approve(address(m), type(uint256).max);
        m.deposit(1_000 * ONE);
        vm.stopPrank();
    }

    function _exec(address target, bytes memory data) internal returns (bool) {
        vm.prank(agent);
        return m.execute(target, data);
    }

    function _approve(address spender, uint256 amt) internal returns (bool) {
        return _exec(address(usdc), abi.encodeWithSelector(usdc.approve.selector, spender, amt));
    }

    function _deposit(MockVault v, uint256 amt) internal returns (bool) {
        return _exec(address(v), abi.encodeWithSelector(DEPOSIT, amt, address(m)));
    }

    // ───────────────────────── logic and access control ─────────────────────────

    // L115: `usdc_ == 0 || owner_ == 0`  ->  `&&`
    function test_mut_L115_constructorRejectsEachZeroAddressAlone() public {
        MandateAccount.Limits memory l = _limits();
        vm.expectRevert(MandateAccount.ZeroAddress.selector);
        new MandateAccount(address(usdc), address(0), agent, l);
        vm.expectRevert(MandateAccount.ZeroAddress.selector);
        new MandateAccount(address(0), owner, agent, l);
    }

    // L145: `navAfter > highWaterMark`  ->  `<`
    function test_mut_L145_executeRaisesHwmOnGain() public {
        assertTrue(_approve(address(vault), 500 * ONE));
        assertTrue(_deposit(vault, 500 * ONE));
        vault.simulateYield(50 * ONE);
        assertTrue(_approve(address(vault), 1)); // any successful agent call checkpoints the HWM
        assertEq(m.highWaterMark(), 1_050 * ONE);
    }

    // L145: an in-limit loss must never lower the high-water mark through execute
    function test_mut_L145_executeNeverLowersHwmOnLoss() public {
        assertTrue(_approve(address(vault), 500 * ONE));
        assertTrue(_deposit(vault, 500 * ONE));
        vault.simulateLoss(100); // 1% of the vault = 0.5% of NAV, inside the 5% drawdown band
        assertTrue(_approve(address(vault), 1));
        assertEq(m.highWaterMark(), 1_000 * ONE);
        assertFalse(m.frozen());
    }

    // L197: `dep > l.maxDeployed && dep > deployedBefore`  ->  `dep < deployedBefore`
    function test_mut_L197_deployedCapBreachFreezesAndRollsBack() public {
        vm.startPrank(owner);
        m.setVenue(address(other), true, uint128(600 * ONE), address(otherValuer));
        m.setRule(address(other), DEPOSIT, true, 0x02);
        vm.stopPrank();

        assertTrue(_approve(address(vault), 500 * ONE));
        assertTrue(_deposit(vault, 500 * ONE));
        assertTrue(_approve(address(other), 400 * ONE));

        // 500 + 400 = 900 > maxDeployed 800, while each venue stays under its own 600 cap
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_DEPLOYED_CAP(), address(other), DEPOSIT);
        assertFalse(_deposit(other, 400 * ONE));
        assertTrue(m.frozen());
        assertEq(other.balanceOf(address(m)), 0, "deposit rolled back");
        assertEq(usdc.balanceOf(address(m)), 500 * ONE);
    }

    function test_mut_L197_deployedAtCapIsAllowed() public {
        vm.startPrank(owner);
        m.setVenue(address(other), true, uint128(600 * ONE), address(otherValuer));
        m.setRule(address(other), DEPOSIT, true, 0x02);
        vm.stopPrank();
        _approve(address(vault), 500 * ONE);
        _deposit(vault, 500 * ONE);
        _approve(address(other), 300 * ONE);
        assertTrue(_deposit(other, 300 * ONE)); // exactly 800
        assertFalse(m.frozen());
    }

    // L249: `freeze() external onlyOwner`  ->  no modifier
    function test_mut_L249_onlyOwnerCanFreeze() public {
        vm.prank(attacker);
        vm.expectRevert(MandateAccount.NotOwner.selector);
        m.freeze();
        vm.prank(agent);
        vm.expectRevert(MandateAccount.NotOwner.selector);
        m.freeze();
        assertFalse(m.frozen());
    }

    // L280: `venue == 0 || venue == usdc || venue == this`  ->  `&&`
    function test_mut_L280_setVenueRejectsZeroUsdcAndSelf() public {
        vm.startPrank(owner);
        vm.expectRevert(MandateAccount.ZeroAddress.selector);
        m.setVenue(address(0), true, 1, address(valuer));
        vm.expectRevert(MandateAccount.ZeroAddress.selector);
        m.setVenue(address(usdc), true, 1, address(valuer));
        vm.expectRevert(MandateAccount.ZeroAddress.selector);
        m.setVenue(address(m), true, 1, address(valuer));
        vm.stopPrank();
        assertEq(m.venueList().length, 1);
    }

    // L322 (3 mutants): `(highWaterMark * (BPS - maxDrawdownBps)) / BPS`
    function test_mut_L322_drawdownFloorValue() public {
        assertEq(m.drawdownFloor(), 950 * ONE); // 1000 * (1 - 5%)
        vm.prank(owner);
        m.withdraw(200 * ONE, owner);
        assertEq(m.drawdownFloor(), 760 * ONE);
    }

    // L332: `data.length < 68`  ->  `> 68`
    function test_mut_L332_shortApproveIsBadApprove() public {
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_BAD_APPROVE(), address(usdc), usdc.approve.selector);
        assertFalse(_exec(address(usdc), abi.encodeWithSelector(usdc.approve.selector, address(vault))));
        assertTrue(m.frozen());
    }

    function test_mut_L332_approveWithTrailingBytesStillChecked() public {
        bytes memory data = abi.encodePacked(
            abi.encodeWithSelector(usdc.approve.selector, address(vault), 100 * ONE), bytes32(uint256(1))
        );
        assertTrue(_exec(address(usdc), data));
        assertEq(usdc.allowance(address(m), address(vault)), 100 * ONE);
    }

    // L332: `sel != approve || data.length < 68`  ->  `&&`
    // The agent must not be able to send USDC straight to an active venue (or anyone) with transfer/transferFrom.
    function test_mut_L332_transferToActiveVenueIsBadApprove() public {
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_BAD_APPROVE(), address(usdc), usdc.transfer.selector);
        assertFalse(_exec(address(usdc), abi.encodeWithSelector(usdc.transfer.selector, address(vault), 1)));
        assertTrue(m.frozen());
        assertEq(usdc.balanceOf(address(m)), 1_000 * ONE);
    }

    function test_mut_L332_transferFromIsBadApprove() public {
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_BAD_APPROVE(), address(usdc), usdc.transferFrom.selector);
        assertFalse(
            _exec(address(usdc), abi.encodeWithSelector(usdc.transferFrom.selector, address(vault), address(m), 1))
        );
        assertTrue(m.frozen());
    }

    // L350 (2 mutants): `data.length < 4 + 32 * (i + 1)`
    function test_mut_L350_shortCalldataForGuardedArgIsBadArg() public {
        _approve(address(vault), 100 * ONE);
        // deposit(uint256,address) with the guarded receiver word missing
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Breach(m.R_BAD_ARG(), address(vault), DEPOSIT);
        assertFalse(_exec(address(vault), abi.encodeWithSelector(DEPOSIT, 100 * ONE)));
        assertTrue(m.frozen());
    }

    // L385: `drawdown > BPS || loss > BPS || expiry <= now`  ->  `&&`
    function test_mut_L385_eachBadLimitRejectedAlone() public {
        MandateAccount.Limits memory l = _limits();
        vm.startPrank(owner);

        l.maxDrawdownBps = 10_001;
        vm.expectRevert(MandateAccount.BadLimits.selector);
        m.setLimits(l);

        l = _limits();
        l.maxLossPerCallBps = 10_001;
        vm.expectRevert(MandateAccount.BadLimits.selector);
        m.setLimits(l);

        l = _limits();
        l.expiry = uint64(block.timestamp);
        vm.expectRevert(MandateAccount.BadLimits.selector);
        m.setLimits(l);

        // boundary values are accepted
        l = _limits();
        l.maxDrawdownBps = 10_000;
        l.maxLossPerCallBps = 10_000;
        l.expiry = uint64(block.timestamp + 1);
        m.setLimits(l);
        vm.stopPrank();
    }

    // ───────────────── reentrancy guard on owner-only functions ─────────────────
    // L219 / L226 / L241: `nonReentrant` removed from deposit / withdraw / ownerExecute.
    // Only reachable when the owner is a contract that calls back into the account.

    function _reentrantOwner() internal returns (ReentrantOwner ro, MandateAccount acct) {
        ro = new ReentrantOwner();
        vm.prank(address(ro));
        acct = MandateAccount(payable(factory.create(agent, _limits())));
        ro.bind(acct);
        usdc.mint(address(ro), 100 * ONE);
        vm.prank(address(ro));
        usdc.approve(address(acct), type(uint256).max);
        vm.prank(address(ro));
        acct.deposit(50 * ONE);
    }

    function _expectReentrancy() internal {
        vm.expectRevert(
            abi.encodeWithSelector(
                MandateAccount.VenueCallFailed.selector, abi.encodeWithSelector(MandateAccount.Reentrancy.selector)
            )
        );
    }

    function test_mut_L219_ownerCannotReenterDeposit() public {
        (ReentrantOwner ro, MandateAccount acct) = _reentrantOwner();
        _expectReentrancy();
        ro.attack(abi.encodeWithSelector(acct.deposit.selector, 10 * ONE));
    }

    function test_mut_L226_ownerCannotReenterWithdraw() public {
        (ReentrantOwner ro, MandateAccount acct) = _reentrantOwner();
        _expectReentrancy();
        ro.attack(abi.encodeWithSelector(acct.withdraw.selector, 10 * ONE, address(ro)));
    }

    function test_mut_L241_ownerCannotReenterOwnerExecute() public {
        (ReentrantOwner ro, MandateAccount acct) = _reentrantOwner();
        bytes memory innerCall = abi.encodeWithSelector(
            acct.ownerExecute.selector, address(usdc), 0, abi.encodeWithSelector(usdc.transfer.selector, address(ro), 1)
        );
        _expectReentrancy();
        ro.attack(innerCall);
    }

    // ─────────────────────────────── events ───────────────────────────────

    // L123: AgentSet in the constructor
    function test_mut_L123_constructorEmitsAgentSet() public {
        vm.expectEmit(true, false, false, true);
        emit MandateAccount.AgentSet(agent);
        new MandateAccount(address(usdc), owner, agent, _limits());
    }

    // L146: Executed
    function test_mut_L146_executeEmitsExecuted() public {
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.Executed(address(usdc), usdc.approve.selector, 1_000 * ONE, 1_000 * ONE);
        _approve(address(vault), 100 * ONE);
    }

    // L165: Note
    function test_mut_L165_noteEmitsNote() public {
        vm.expectEmit(true, false, false, true, address(m));
        emit MandateAccount.Note("tag", keccak256("x"), "ipfs://x");
        vm.prank(agent);
        m.note("tag", keccak256("x"), "ipfs://x");
    }

    // L214: Checkpoint in poke
    function test_mut_L214_pokeEmitsCheckpoint() public {
        _approve(address(vault), 300 * ONE);
        _deposit(vault, 300 * ONE);
        vm.expectEmit(false, false, false, true, address(m));
        emit MandateAccount.Checkpoint(1_000 * ONE, 1_000 * ONE, 300 * ONE);
        m.poke();
    }

    // L222: Deposited
    function test_mut_L222_depositEmitsDeposited() public {
        vm.expectEmit(false, false, false, true, address(m));
        emit MandateAccount.Deposited(100 * ONE, 1_100 * ONE);
        vm.prank(owner);
        m.deposit(100 * ONE);
    }

    // L233: Withdrawn
    function test_mut_L233_withdrawEmitsWithdrawn() public {
        vm.expectEmit(true, false, false, true, address(m));
        emit MandateAccount.Withdrawn(owner, 200 * ONE, 800 * ONE);
        vm.prank(owner);
        m.withdraw(200 * ONE, owner);
    }

    // L252: Frozen(OWNER), once only
    function test_mut_L252_freezeEmitsFrozenOwner() public {
        vm.expectEmit(true, false, false, true, address(m));
        emit MandateAccount.Frozen(m.R_OWNER());
        vm.prank(owner);
        m.freeze();
        assertTrue(m.frozen());
    }

    // L261: Unfrozen
    function test_mut_L261_unfreezeEmitsUnfrozen() public {
        vm.startPrank(owner);
        m.freeze();
        vm.expectEmit(false, false, false, true, address(m));
        emit MandateAccount.Unfrozen(1_000 * ONE);
        m.unfreeze();
        vm.stopPrank();
    }

    // L267: Checkpoint in resetHighWaterMark
    function test_mut_L267_resetHwmEmitsCheckpoint() public {
        _approve(address(vault), 300 * ONE);
        _deposit(vault, 300 * ONE);
        vault.simulateYield(30 * ONE);
        vm.expectEmit(false, false, false, true, address(m));
        emit MandateAccount.Checkpoint(1_030 * ONE, 1_030 * ONE, 330 * ONE);
        vm.prank(owner);
        m.resetHighWaterMark();
    }

    // L272: AgentSet in setAgent
    function test_mut_L272_setAgentEmitsAgentSet() public {
        vm.expectEmit(true, false, false, true, address(m));
        emit MandateAccount.AgentSet(attacker);
        vm.prank(owner);
        m.setAgent(attacker);
    }

    // L295: VenueSet
    function test_mut_L295_setVenueEmitsVenueSet() public {
        vm.expectEmit(true, false, false, true, address(m));
        emit MandateAccount.VenueSet(address(other), true, uint128(5 * ONE), address(otherValuer));
        vm.prank(owner);
        m.setVenue(address(other), true, uint128(5 * ONE), address(otherValuer));
    }

    // L304: RuleSet
    function test_mut_L304_setRuleEmitsRuleSet() public {
        vm.expectEmit(true, true, false, true, address(m));
        emit MandateAccount.RuleSet(address(vault), DEPOSIT, false, 0);
        vm.prank(owner);
        m.setRule(address(vault), DEPOSIT, false, 0);
    }

    // L371: Frozen(reason) on a breach
    function test_mut_L371_breachEmitsFrozenWithReason() public {
        vm.expectEmit(true, false, false, true, address(m));
        emit MandateAccount.Frozen(m.R_NOT_ALLOWED());
        assertFalse(_exec(address(other), abi.encodeWithSelector(DEPOSIT, 1, address(m))));
    }

    // L387: LimitsSet
    function test_mut_L387_setLimitsEmitsLimitsSet() public {
        MandateAccount.Limits memory l = _limits();
        l.maxDrawdownBps = 300;
        vm.expectEmit(false, false, false, true, address(m));
        emit MandateAccount.LimitsSet(l);
        vm.prank(owner);
        m.setLimits(l);
    }

    // MandateFactory L34: MandateCreated
    function test_mut_FactoryL34_createEmitsMandateCreated() public {
        // the address is CREATE2-derived from the caller: learn it from a simulated call
        uint256 snap = vm.snapshotState();
        vm.prank(attacker);
        address predicted = factory.create(agent, _limits());
        vm.revertToState(snap);
        vm.expectEmit(true, true, false, true, address(factory));
        emit MandateFactory.MandateCreated(attacker, agent, predicted, _limits());
        vm.prank(attacker);
        address created = factory.create(agent, _limits());
        assertEq(created, predicted);
    }
}
