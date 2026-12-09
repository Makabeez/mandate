// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {Test, Vm} from "forge-std/Test.sol";
import {MandateAccount} from "../src/MandateAccount.sol";
import {MandateFactory} from "../src/MandateFactory.sol";
import {ERC4626Valuer} from "../src/valuers/ERC4626Valuer.sol";
import {BalanceValuer} from "../src/valuers/BalanceValuer.sol";
import {MockUSDC, MockVault} from "./mocks/Mocks.sol";

/// ERC-4626-style vault whose views revert while paused (from the Olympix PoC for 5.1.2).
contract PausableVault {
    MockUSDC public immutable token;
    mapping(address => uint256) public balanceOf;
    uint256 public totalSupply;
    bool public paused;

    constructor(MockUSDC t) {
        token = t;
    }

    function asset() external view returns (address) {
        return address(token);
    }

    function setPaused(bool p) external {
        paused = p;
    }

    function convertToAssets(uint256 shares) public view returns (uint256) {
        require(!paused, "vault paused");
        return totalSupply == 0 ? shares : (shares * token.balanceOf(address(this))) / totalSupply;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256 shares) {
        require(!paused, "vault paused");
        shares = totalSupply == 0 ? assets : (assets * totalSupply) / token.balanceOf(address(this));
        token.transferFrom(msg.sender, address(this), assets);
        balanceOf[receiver] += shares;
        totalSupply += shares;
    }
}

/// 1:1 receipt-token venue (from the Olympix PoC for 5.2.3).
contract ReceiptVenue {
    MockUSDC public immutable token;
    mapping(address => uint256) public balanceOf;

    constructor(MockUSDC t) {
        token = t;
    }

    function deposit(uint256 assets, address receiver) external returns (uint256) {
        token.transferFrom(msg.sender, address(this), assets);
        balanceOf[receiver] += assets;
        return assets;
    }

    function transfer(address to, uint256 a) external returns (bool) {
        balanceOf[msg.sender] -= a;
        balanceOf[to] += a;
        return true;
    }
}

/// Valuers that misbehave in the ways `withdraw` must survive.
contract GasBurnValuer {
    function valueOf(address) external view returns (uint256 i) {
        while (gasleft() > 0) ++i;
    }
}

contract EmptyReturnValuer {
    fallback() external {}
}

contract FixedValuer {
    uint256 public immutable v;

    constructor(uint256 v_) {
        v = v_;
    }

    function valueOf(address) external view returns (uint256) {
        return v;
    }
}

/// One or more tests per issue in the Olympix BugPoCer report for commit 776d990.
/// O-01 = 5.1.1, O-02 = 5.1.2, O-03 = 5.1.3 (a, b), O-04 = 5.1.4 (a, b), O-07 = 5.2.3.
/// (O-05, O-06 and O-08 keep their existing tests: test_F04_* and test_F11_*.)
/// Tests of fixed issues assert the fixed behavior, so they fail on the scanned commit.
contract BugPoCerFindingsTest is Test {
    MockUSDC usdc;
    MockVault vault;
    MockVault other;
    MandateFactory factory;
    MandateAccount m;

    address owner = makeAddr("owner");
    address agent = makeAddr("agent");
    address attacker = makeAddr("attacker");

    uint256 constant ONE = 1e6;
    bytes4 constant DEPOSIT = bytes4(keccak256("deposit(uint256,address)"));

    function _limits(uint16 lossBps) internal view returns (MandateAccount.Limits memory) {
        return MandateAccount.Limits({
            maxDeployed: uint128(2_000 * ONE),
            maxDrawdownBps: 500,
            maxLossPerCallBps: lossBps,
            expiry: uint64(block.timestamp + 30 days)
        });
    }

    function _erc4626Valuer(address v) internal returns (address) {
        return address(new ERC4626Valuer(v, address(usdc)));
    }

    function setUp() public {
        usdc = new MockUSDC();
        vault = new MockVault(usdc);
        other = new MockVault(usdc);
        factory = new MandateFactory(address(usdc));

        vm.startPrank(owner);
        m = MandateAccount(payable(factory.create(agent, _limits(10))));
        m.setVenue(address(vault), true, uint128(600 * ONE), _erc4626Valuer(address(vault)));
        m.setRule(address(vault), DEPOSIT, true, 0x02);
        m.setVenue(address(other), true, uint128(600 * ONE), _erc4626Valuer(address(other)));
        m.setRule(address(other), DEPOSIT, true, 0x02);
        usdc.mint(owner, 1_000 * ONE);
        usdc.approve(address(m), type(uint256).max);
        m.deposit(1_000 * ONE);
        vm.stopPrank();
    }

    function _approve(MandateAccount a, address spender, uint256 amt) internal returns (bool) {
        vm.prank(agent);
        return a.execute(address(usdc), abi.encodeWithSelector(usdc.approve.selector, spender, amt));
    }

    function _deposit(MandateAccount a, address v, uint256 amt) internal returns (bool) {
        vm.prank(agent);
        return a.execute(v, abi.encodeWithSelector(DEPOSIT, amt, address(a)));
    }

    function _allowance(address v) internal view returns (uint256) {
        return usdc.allowance(address(m), v);
    }

    // ═════════ O-01 (5.1.1, Fixed): CREATE nonce front-run ═════════

    /// The Olympix PoC flow: the victim's script simulates create(), an attacker's create() lands first.
    function test_O01_frontRunCannotTakeSimulatedAddress() public {
        address victim = makeAddr("victim");
        MandateAccount.Limits memory l = _limits(10);
        usdc.mint(victim, 500 * ONE);

        // 1. forge script simulation records the address
        uint256 snap = vm.snapshotState();
        vm.prank(victim);
        address simulated = factory.create(agent, l);
        vm.revertToState(snap);

        // 2. the attacker front-runs with the very same arguments
        vm.prank(attacker);
        address attackerMandate = factory.create(agent, l);
        assertTrue(attackerMandate != simulated, "attacker cannot deploy to the victim's address");
        assertEq(simulated.code.length, 0, "the simulated address is still free");

        // 3. the victim's already-signed transactions land and all hit the victim's own account
        vm.startPrank(victim);
        address real = factory.create(agent, l);
        assertEq(real, simulated, "the victim gets exactly the simulated address");
        assertEq(MandateAccount(payable(real)).owner(), victim);
        usdc.approve(simulated, 500 * ONE);
        MandateAccount(payable(simulated)).deposit(500 * ONE);
        vm.stopPrank();

        assertEq(usdc.balanceOf(simulated), 500 * ONE);
        assertEq(usdc.balanceOf(attacker), 0);
    }

    function test_O01_sameOwnerSameArgsGetsDistinctAccounts() public {
        MandateAccount.Limits memory l = _limits(10);
        vm.startPrank(attacker);
        address a = factory.create(agent, l);
        address b = factory.create(agent, l);
        vm.stopPrank();
        assertTrue(a != b);
        assertEq(factory.mandatesOf(attacker).length, 2);
        assertTrue(factory.isMandate(a) && factory.isMandate(b));
    }

    // ═════════ O-02 (5.1.2, Fixed): withdraw depended on valuer reads ═════════

    function _pausedVaultAccount() internal returns (MandateAccount a, PausableVault pv) {
        pv = new PausableVault(usdc);
        vm.startPrank(owner);
        a = MandateAccount(payable(factory.create(agent, _limits(10))));
        a.setVenue(address(pv), true, uint128(600 * ONE), _erc4626Valuer(address(pv)));
        a.setRule(address(pv), DEPOSIT, true, 0x02);
        usdc.mint(owner, 1_000 * ONE);
        usdc.approve(address(a), type(uint256).max);
        a.deposit(1_000 * ONE);
        vm.stopPrank();
        assertTrue(_approve(a, address(pv), 400 * ONE));
        assertTrue(_deposit(a, address(pv), 400 * ONE));
    }

    /// The Olympix PoC: 400 USDC in a vault that gets paused, 600 idle.
    function test_O02_pausedVenueDoesNotBlockWithdrawOfIdleUsdc() public {
        (MandateAccount a, PausableVault pv) = _pausedVaultAccount();
        pv.setPaused(true);
        vm.expectRevert();
        a.nav(); // the valuer really is broken

        uint256 before = usdc.balanceOf(owner);
        vm.expectEmit(false, false, false, true, address(a));
        emit MandateAccount.HwmRescaleSkipped(600 * ONE);
        vm.expectEmit(true, false, false, true, address(a));
        emit MandateAccount.Withdrawn(owner, 600 * ONE, 1_000 * ONE);
        vm.prank(owner);
        a.withdraw(600 * ONE, owner);

        assertEq(usdc.balanceOf(owner) - before, 600 * ONE);
        assertEq(a.highWaterMark(), 1_000 * ONE, "mark left as is: NAV could not be read");
    }

    /// Leaving the mark untouched is the strict choice: once the vault is back, the account
    /// reads as below its floor and freezes until the owner rebases the mark.
    function test_O02_markStaysStrictUntilOwnerRebases() public {
        (MandateAccount a, PausableVault pv) = _pausedVaultAccount();
        pv.setPaused(true);
        vm.prank(owner);
        a.withdraw(600 * ONE, owner);
        pv.setPaused(false);

        a.poke();
        assertTrue(a.frozen(), "NAV 400 against an unscaled mark of 1000");
        vm.prank(owner);
        a.unfreeze();
        assertEq(a.highWaterMark(), 400 * ONE);
        assertFalse(a.frozen());
    }

    function test_O02_gasBurningValuerDoesNotBlockWithdraw() public {
        // a valuer that burns all the gas it is given: without the per-valuer budget only
        // 1/64 of the call's gas would be left, too little for the transfer
        GasBurnValuer g = new GasBurnValuer();
        vm.prank(owner);
        m.setVenue(address(vault), true, uint128(600 * ONE), address(g));
        vm.prank(owner);
        m.withdraw{gas: 1_200_000}(250 * ONE, owner);
        assertEq(usdc.balanceOf(owner), 250 * ONE);
        assertEq(m.highWaterMark(), 1_000 * ONE);
    }

    function test_O02_valuerReturningNoDataDoesNotBlockWithdraw() public {
        EmptyReturnValuer e = new EmptyReturnValuer();
        vm.prank(owner);
        m.setVenue(address(vault), true, uint128(600 * ONE), address(e));
        vm.expectEmit(false, false, false, true, address(m));
        emit MandateAccount.HwmRescaleSkipped(250 * ONE);
        vm.prank(owner);
        m.withdraw(250 * ONE, owner);
        assertEq(usdc.balanceOf(owner), 250 * ONE);
        assertEq(m.highWaterMark(), 1_000 * ONE);
    }

    function test_O02_overflowingValuersDoNotBlockWithdraw() public {
        vm.startPrank(owner);
        m.setVenue(address(vault), true, uint128(600 * ONE), address(new FixedValuer(type(uint256).max)));
        m.setVenue(address(other), true, uint128(600 * ONE), address(new FixedValuer(1)));
        m.withdraw(250 * ONE, owner);
        vm.stopPrank();
        assertEq(usdc.balanceOf(owner), 250 * ONE);
        assertEq(m.highWaterMark(), 1_000 * ONE);
    }

    /// idle USDC + a huge (but single) valuer value overflows only at the final sum
    function test_O02_overflowOnIdlePlusDeployedDoesNotBlockWithdraw() public {
        vm.startPrank(owner);
        m.setVenue(address(vault), true, uint128(600 * ONE), address(new FixedValuer(type(uint256).max)));
        m.withdraw(250 * ONE, owner);
        vm.stopPrank();
        assertEq(usdc.balanceOf(owner), 250 * ONE);
        assertEq(m.highWaterMark(), 1_000 * ONE);
    }

    function test_O02_healthyWithdrawStillRescalesAndEmitsNoSkip() public {
        assertTrue(_approve(m, address(vault), 400 * ONE));
        assertTrue(_deposit(m, address(vault), 400 * ONE));
        vm.recordLogs();
        vm.prank(owner);
        m.withdraw(250 * ONE, owner);
        assertEq(m.highWaterMark(), 750 * ONE);
        bytes32 skipped = keccak256("HwmRescaleSkipped(uint256)");
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) {
            assertTrue(logs[i].topics[0] != skipped, "no skip on a healthy read");
        }
    }

    function test_O02_valuerGasBudget() public view {
        assertEq(m.VALUER_GAS(), 1_000_000);
    }

    // ═════════ O-03 (5.1.3, Fixed): residual USDC allowances to venues ═════════

    /// 5.1.3 a, the Olympix PoC: approve 600, deposit 100, then try to pull the rest.
    function test_O03a_leftoverAllowanceRevokedAfterVenueCall() public {
        assertTrue(_approve(m, address(vault), 600 * ONE));
        assertEq(_allowance(address(vault)), 600 * ONE);
        assertTrue(_deposit(m, address(vault), 100 * ONE));
        assertEq(_allowance(address(vault)), 0, "what the venue did not pull is revoked");

        vm.prank(address(vault));
        vm.expectRevert();
        usdc.transferFrom(address(m), attacker, 1);
        assertEq(m.nav(), 1_000 * ONE);
        assertGe(m.nav(), m.drawdownFloor());
    }

    function test_O03a_eachDepositNeedsItsOwnApproval() public {
        assertTrue(_approve(m, address(vault), 600 * ONE));
        assertTrue(_deposit(m, address(vault), 100 * ONE));
        // no allowance left: the venue call fails, which is not a breach
        assertFalse(_deposit(m, address(vault), 100 * ONE));
        assertFalse(m.frozen());
        assertTrue(_approve(m, address(vault), 100 * ONE));
        assertTrue(_deposit(m, address(vault), 100 * ONE));
        assertEq(vault.balanceOf(address(m)), 200 * ONE);
    }

    function test_O03a_callToOneVenueKeepsAnotherVenuesAllowance() public {
        assertTrue(_approve(m, address(vault), 100 * ONE));
        assertTrue(_approve(m, address(other), 200 * ONE));
        assertTrue(_deposit(m, address(vault), 100 * ONE));
        assertEq(_allowance(address(other)), 200 * ONE);
    }

    function test_O03a_approveItselfIsNotRevoked() public {
        assertTrue(_approve(m, address(vault), 100 * ONE));
        assertEq(_allowance(address(vault)), 100 * ONE);
    }

    function test_O03a_breachRevokesAllAllowances() public {
        assertTrue(_approve(m, address(vault), 300 * ONE));
        assertTrue(_approve(m, address(other), 200 * ONE));
        // a blocked call freezes the account
        vm.prank(agent);
        assertFalse(m.execute(address(usdc), abi.encodeWithSelector(usdc.transfer.selector, attacker, 1)));
        assertTrue(m.frozen());
        assertEq(_allowance(address(vault)), 0);
        assertEq(_allowance(address(other)), 0);
    }

    function test_O03a_ownerFreezeRevokesAllAllowances() public {
        assertTrue(_approve(m, address(vault), 300 * ONE));
        assertTrue(_approve(m, address(other), 200 * ONE));
        vm.prank(owner);
        m.freeze();
        assertEq(_allowance(address(vault)), 0);
        assertEq(_allowance(address(other)), 0);
    }

    function test_O03a_setAgentRevokesAllAllowances() public {
        assertTrue(_approve(m, address(vault), 300 * ONE));
        assertTrue(_approve(m, address(other), 200 * ONE));
        vm.prank(owner);
        m.setAgent(attacker);
        assertEq(_allowance(address(vault)), 0);
        assertEq(_allowance(address(other)), 0);
    }

    function test_O03a_pokeAfterExpiryRevokesAllAllowances() public {
        assertTrue(_approve(m, address(vault), 300 * ONE));
        assertTrue(_approve(m, address(other), 200 * ONE));
        m.poke();
        assertEq(_allowance(address(vault)), 300 * ONE, "untouched before expiry");

        vm.warp(block.timestamp + 30 days - 1);
        m.poke();
        assertEq(_allowance(address(other)), 200 * ONE, "untouched one second before expiry");

        vm.warp(block.timestamp + 1);
        vm.prank(attacker); // anyone
        m.poke();
        assertEq(_allowance(address(vault)), 0);
        assertEq(_allowance(address(other)), 0);
        assertFalse(m.frozen());
    }

    /// 5.1.3 b, the Olympix PoC: approve 500 under a 600 cap, owner cuts the cap to 0 and keeps the venue active.
    function test_O03b_capCutRevokesLargerAllowance() public {
        assertTrue(_approve(m, address(vault), 500 * ONE));
        vm.prank(owner);
        m.setVenue(address(vault), true, 0, address(0));
        assertEq(_allowance(address(vault)), 0);
        vm.prank(address(vault));
        vm.expectRevert();
        usdc.transferFrom(address(m), attacker, 500 * ONE);
        assertEq(usdc.balanceOf(attacker), 0);
    }

    function test_O03b_capCutBelowAllowanceRevokes_capAtAllowanceKeeps() public {
        assertTrue(_approve(m, address(vault), 500 * ONE));
        vm.startPrank(owner);
        m.setVenue(address(vault), true, uint128(500 * ONE), address(0));
        assertEq(_allowance(address(vault)), 500 * ONE, "allowance equal to the new cap stays");
        m.setVenue(address(vault), true, uint128(500 * ONE - 1), address(0));
        assertEq(_allowance(address(vault)), 0, "allowance above the new cap is revoked");
        vm.stopPrank();
    }

    function test_O03b_setVenueWithNoAllowanceMakesNoApproveCall() public {
        vm.expectCall(address(usdc), abi.encodeWithSelector(usdc.approve.selector), 0);
        vm.prank(owner);
        m.setVenue(address(vault), false, 0, address(0));
    }

    // ═════════ O-04 (5.1.4, Fixed): high-water mark not ratcheted to live NAV ═════════

    /// Account with a 5% per-call loss limit, 200 in a healthy vault and an allowance to a venue that skims.
    function _yieldThenLossSetup() internal returns (MandateAccount a, MockVault bad) {
        bad = new MockVault(usdc);
        vm.startPrank(owner);
        a = MandateAccount(payable(factory.create(agent, _limits(500))));
        a.setVenue(address(vault), true, uint128(1_000 * ONE), _erc4626Valuer(address(vault)));
        a.setRule(address(vault), DEPOSIT, true, 0x02);
        a.setVenue(address(bad), true, uint128(1_000 * ONE), _erc4626Valuer(address(bad)));
        a.setRule(address(bad), DEPOSIT, true, 0x02);
        usdc.mint(owner, 1_000 * ONE);
        usdc.approve(address(a), type(uint256).max);
        a.deposit(1_000 * ONE);
        vm.stopPrank();
        assertTrue(_approve(a, address(vault), 200 * ONE));
        assertTrue(_deposit(a, address(vault), 200 * ONE));
        assertTrue(_approve(a, address(bad), 400 * ONE));
        // yield nobody checkpoints: NAV 1100, stored mark 1000
        vault.simulateYield(100 * ONE);
        assertEq(a.nav(), 1_100 * ONE);
        assertEq(a.highWaterMark(), 1_000 * ONE);
        bad.setSkim(1_000); // the venue now keeps 10% of every deposit
    }

    /// 5.1.4 a: losses are measured from the live peak (1100), not from the stale mark (1000).
    function test_O04a_lossIsMeasuredFromLivePeak() public {
        (MandateAccount a, MockVault bad) = _yieldThenLossSetup();

        // first lossy call: -40 (3.6% of NAV), inside both limits
        assertTrue(_deposit(a, address(bad), 400 * ONE));
        assertEq(a.nav(), 1_060 * ONE);
        assertEq(a.highWaterMark(), 1_100 * ONE, "the pre-call peak was recorded");
        assertEq(a.drawdownFloor(), 1_045 * ONE);

        // second lossy call would take NAV to 1020, more than 5% under the true peak
        assertTrue(_approve(a, address(bad), 400 * ONE));
        vm.expectEmit(true, true, false, true, address(a));
        emit MandateAccount.Breach(a.R_DRAWDOWN(), address(bad), DEPOSIT);
        assertFalse(_deposit(a, address(bad), 400 * ONE));
        assertTrue(a.frozen());
        assertEq(a.nav(), 1_060 * ONE, "breaching call rolled back");
        assertGe(a.nav() * 10_000, 1_100 * ONE * 9_500, "never more than 5% under the true peak");
    }

    function test_O04a_failedVenueCallDoesNotMoveTheMark() public {
        (MandateAccount a,) = _yieldThenLossSetup();
        // vault has no allowance left, so this venue call reverts and is rolled back
        assertFalse(_deposit(a, address(vault), 50 * ONE));
        assertFalse(a.frozen());
        assertEq(a.highWaterMark(), 1_000 * ONE);
    }

    /// 5.1.4 b: withdraw records the live NAV as the peak before scaling the mark.
    function test_O04b_withdrawRatchetsBeforeRescale() public {
        assertTrue(_approve(m, address(vault), 200 * ONE));
        assertTrue(_deposit(m, address(vault), 200 * ONE));
        vault.simulateYield(100 * ONE); // NAV 1100, mark 1000
        vm.prank(owner);
        m.withdraw(110 * ONE, owner);
        assertEq(m.nav(), 990 * ONE);
        assertEq(m.highWaterMark(), 990 * ONE, "mark tracks NAV, not 1000 * 990 / 1100 = 900");
    }

    function test_O04b_withdrawBelowMarkKeepsProportion() public {
        assertTrue(_approve(m, address(vault), 200 * ONE));
        assertTrue(_deposit(m, address(vault), 200 * ONE));
        vault.simulateLoss(1_000); // NAV 980, mark 1000 (2% under, inside the 5% band)
        vm.prank(owner);
        m.withdraw(98 * ONE, owner);
        assertEq(m.highWaterMark(), 900 * ONE, "1000 * 882 / 980");
    }

    // ═════════ O-07 (5.2.3, Accepted risk): a donation can turn a deposit sized at the cap into a freeze ═════════

    function test_O07_donationAtCapFreezes_ownerRecovers_noFundsLost() public {
        ReceiptVenue rv = new ReceiptVenue(usdc);
        vm.startPrank(owner);
        m.setVenue(address(rv), true, uint128(300 * ONE), address(new BalanceValuer(address(rv))));
        m.setRule(address(rv), DEPOSIT, true, 0x02);
        vm.stopPrank();
        assertTrue(_approve(m, address(rv), 300 * ONE));

        usdc.mint(attacker, 1);
        vm.startPrank(attacker);
        usdc.approve(address(rv), 1);
        rv.deposit(1, attacker);
        rv.transfer(address(m), 1);
        vm.stopPrank();

        assertFalse(_deposit(m, address(rv), 300 * ONE), "deposit sized exactly at the cap now breaches");
        assertTrue(m.frozen());
        assertEq(usdc.balanceOf(address(m)), 1_000 * ONE, "rolled back, nothing lost");

        vm.prank(owner);
        m.unfreeze();
        // with one unit of headroom the same deposit is fine
        assertTrue(_approve(m, address(rv), 300 * ONE - 1));
        assertTrue(_deposit(m, address(rv), 300 * ONE - 1));
        assertFalse(m.frozen());
    }
}
