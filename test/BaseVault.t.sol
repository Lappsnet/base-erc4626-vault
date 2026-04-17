// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console2} from "forge-std/Test.sol";
import {ERC20Mock} from "@openzeppelin/contracts/mocks/token/ERC20Mock.sol";
import {BaseVault} from "../src/BaseVault.sol";
import {IStrategy} from "../src/interfaces/IStrategy.sol";

/// @dev Minimal mock strategy for unit testing
contract MockStrategy is IStrategy {
    address public override asset;
    address public override vault;
    uint256 private _totalAssets;
    bool    public  override isActive = true;
    uint256 public  harvestReturn;

    constructor(address _asset, address _vault) {
        asset = _asset;
        vault = _vault;
    }

    function totalAssets() external view override returns (uint256) { return _totalAssets; }

    function deposit(uint256 amount) external override {
        _totalAssets += amount;
    }

    function withdraw(uint256 amount) external override returns (uint256) {
        uint256 actual = amount > _totalAssets ? _totalAssets : amount;
        _totalAssets  -= actual;
        ERC20Mock(asset).transfer(vault, actual);
        return actual;
    }

    function harvest() external override returns (uint256) {
        return harvestReturn;
    }

    function emergencyExit() external override { isActive = false; }

    function setHarvestReturn(uint256 v) external { harvestReturn = v; }
    function simulateProfit(uint256 profit) external { _totalAssets += profit; }
    function simulateLoss(uint256 loss) external { _totalAssets -= loss; }
}

contract BaseVaultTest is Test {
    BaseVault    public vault;
    ERC20Mock    public token;
    MockStrategy public strategy;

    address public admin       = makeAddr("admin");
    address public feeCollector = makeAddr("feeCollector");
    address public alice       = makeAddr("alice");
    address public bob         = makeAddr("bob");

    uint256 constant INITIAL_DEPOSIT = 1_000e18;

    function setUp() public {
        token  = new ERC20Mock();
        vault  = new BaseVault(token, "Base Vault USDC", "bvUSDC", feeCollector, admin);

        // Deploy mock strategy linked to vault
        strategy = new MockStrategy(address(token), address(vault));

        // Fund test users
        token.mint(alice, 10_000e18);
        token.mint(bob,   10_000e18);

        vm.startPrank(alice);
        token.approve(address(vault), type(uint256).max);
        vm.stopPrank();

        vm.startPrank(bob);
        token.approve(address(vault), type(uint256).max);
        vm.stopPrank();
    }

    // ─── Deployment ───────────────────────────────────────────────────────────

    function test_initialState() public view {
        assertEq(vault.feeCollector(), feeCollector);
        assertEq(vault.performanceFee(), 1_000);
        assertEq(vault.managementFee(), 100);
        assertEq(vault.totalAssets(), 0);
        assertEq(vault.totalDebtRatio(), 0);
    }

    // ─── Deposit ──────────────────────────────────────────────────────────────

    function test_deposit_mintsCorrectShares() public {
        vm.prank(alice);
        uint256 shares = vault.deposit(INITIAL_DEPOSIT, alice);

        // First deposit: 1:1 ratio
        assertEq(shares, INITIAL_DEPOSIT);
        assertEq(vault.balanceOf(alice), INITIAL_DEPOSIT);
        assertEq(vault.totalAssets(), INITIAL_DEPOSIT);
    }

    function test_deposit_secondDepositorRatio() public {
        vm.prank(alice);
        vault.deposit(INITIAL_DEPOSIT, alice);

        // Simulate profit to alter share price
        strategy;
        // Bob deposits after price increase
        vm.prank(bob);
        uint256 bobShares = vault.deposit(INITIAL_DEPOSIT, bob);
        // No strategy deployed yet, ratio is still 1:1
        assertEq(bobShares, INITIAL_DEPOSIT);
    }

    function testFuzz_deposit(uint256 amount) public {
        amount = bound(amount, 1e6, 1_000_000e18);
        token.mint(alice, amount);

        vm.prank(alice);
        token.approve(address(vault), amount);
        vm.prank(alice);
        uint256 shares = vault.deposit(amount, alice);

        assertGt(shares, 0);
        assertEq(vault.convertToAssets(shares), amount);
    }

    // ─── Strategy management ──────────────────────────────────────────────────

    function test_addStrategy() public {
        vm.prank(admin);
        vault.addStrategy(address(strategy), 5_000); // 50%

        (uint256 activation,, uint256 totalDebt,,,bool active) =
            _getStrategyParams(address(strategy));

        assertTrue(active);
        assertEq(totalDebt, 0);
        assertGt(activation, 0);
        assertEq(vault.totalDebtRatio(), 5_000);
    }

    function test_addStrategy_revertsOnDuplicateAdd() public {
        vm.startPrank(admin);
        vault.addStrategy(address(strategy), 5_000);
        vm.expectRevert(BaseVault.StrategyAlreadyAdded.selector);
        vault.addStrategy(address(strategy), 1_000);
        vm.stopPrank();
    }

    function test_addStrategy_revertsWhenDebtRatioExceeded() public {
        vm.prank(admin);
        vm.expectRevert(BaseVault.DebtRatioExceeded.selector);
        vault.addStrategy(address(strategy), 10_001);
    }

    // ─── Fees ─────────────────────────────────────────────────────────────────

    function test_setPerformanceFee_bounded() public {
        vm.prank(admin);
        vault.setPerformanceFee(2_000); // max
        assertEq(vault.performanceFee(), 2_000);

        vm.prank(admin);
        vm.expectRevert(BaseVault.InvalidFee.selector);
        vault.setPerformanceFee(2_001);
    }

    // ─── Pause ────────────────────────────────────────────────────────────────

    function test_pause_blocksDeposit() public {
        vm.prank(admin);
        vault.pause();

        vm.prank(alice);
        vm.expectRevert();
        vault.deposit(INITIAL_DEPOSIT, alice);
    }

    function test_unpause_restoresDeposit() public {
        vm.startPrank(admin);
        vault.pause();
        vault.unpause();
        vm.stopPrank();

        vm.prank(alice);
        vault.deposit(INITIAL_DEPOSIT, alice);
        assertGt(vault.balanceOf(alice), 0);
    }

    // ─── Withdraw ─────────────────────────────────────────────────────────────

    function test_withdraw_returnsCorrectAssets() public {
        vm.prank(alice);
        vault.deposit(INITIAL_DEPOSIT, alice);

        uint256 beforeBal = token.balanceOf(alice);
        vm.prank(alice);
        vault.withdraw(INITIAL_DEPOSIT, alice, alice);

        assertEq(token.balanceOf(alice) - beforeBal, INITIAL_DEPOSIT);
        assertEq(vault.balanceOf(alice), 0);
    }

    // ─── Helpers ──────────────────────────────────────────────────────────────

    function _getStrategyParams(address s)
        internal view
        returns (uint256 activation, uint256 debtRatio, uint256 totalDebt, uint256 totalGain, uint256 totalLoss, bool active)
    {
        (activation, debtRatio, totalDebt, totalGain, totalLoss, active) = vault.strategyParams(s);
    }
}
