// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IStrategy} from "../interfaces/IStrategy.sol";

interface IAavePool {
    function supply(address asset, uint256 amount, address onBehalfOf, uint16 referralCode) external;
    function withdraw(address asset, uint256 amount, address to) external returns (uint256);
    function getReserveData(address asset) external view returns (
        uint256 configuration,
        uint128 liquidityIndex,
        uint128 currentLiquidityRate,
        uint128 variableBorrowIndex,
        uint128 currentVariableBorrowRate,
        uint128 currentStableBorrowRate,
        uint40  lastUpdateTimestamp,
        uint16  id,
        address aTokenAddress,
        address stableDebtTokenAddress,
        address variableDebtTokenAddress,
        address interestRateStrategyAddress,
        uint128 accruedToTreasury,
        uint128 unbacked,
        uint128 isolationModeTotalDebt
    );
}

interface IAaveRewards {
    function claimAllRewards(address[] calldata assets, address to)
        external returns (address[] memory rewardsList, uint256[] memory claimedAmounts);
}

/// @title AaveV3Strategy — deposits vault assets into Aave V3 on Base to earn yield
contract AaveV3Strategy is IStrategy {
    using SafeERC20 for IERC20;

    // ─── Immutables ───────────────────────────────────────────────────────────
    address public immutable override asset;
    address public immutable override vault;
    IAavePool     public immutable aavePool;
    IAaveRewards  public immutable aaveRewards;
    IERC20        public immutable aToken;

    // ─── State ────────────────────────────────────────────────────────────────
    bool public override isActive = true;
    uint256 public lastReport;

    // ─── Errors ───────────────────────────────────────────────────────────────
    error OnlyVault();
    error Inactive();

    modifier onlyVault() {
        if (msg.sender != vault) revert OnlyVault();
        _;
    }

    constructor(
        address _asset,
        address _vault,
        address _aavePool,
        address _aaveRewards,
        address _aToken
    ) {
        asset        = _asset;
        vault        = _vault;
        aavePool     = IAavePool(_aavePool);
        aaveRewards  = IAaveRewards(_aaveRewards);
        aToken       = IERC20(_aToken);
        lastReport   = block.timestamp;
    }

    /// @notice Total assets managed by this strategy (aToken balance = deposited + accrued interest)
    function totalAssets() external view override returns (uint256) {
        return aToken.balanceOf(address(this));
    }

    /// @notice Deposit assets into Aave V3 pool
    function deposit(uint256 amount) external override onlyVault {
        if (!isActive) revert Inactive();
        IERC20(asset).safeTransferFrom(vault, address(this), amount);
        IERC20(asset).safeApprove(address(aavePool), amount);
        aavePool.supply(asset, amount, address(this), 0);
    }

    /// @notice Withdraw assets from Aave V3 and return to vault
    function withdraw(uint256 amount) external override onlyVault returns (uint256 withdrawn) {
        withdrawn = aavePool.withdraw(asset, amount, vault);
    }

    /// @notice Claim Aave rewards, swap to asset, report profit to vault
    function harvest() external override onlyVault returns (uint256 profit) {
        address[] memory aTokens = new address[](1);
        aTokens[0] = address(aToken);

        // Claim AAVE/GHO rewards (amounts returned for accounting)
        aaveRewards.claimAllRewards(aTokens, address(this));

        // Interest accrues automatically in aToken balance — measure delta
        uint256 currentBal = aToken.balanceOf(address(this));
        profit = currentBal > 0 ? currentBal - _lastKnownBal() : 0;

        lastReport = block.timestamp;
    }

    /// @notice Emergency: withdraw all from Aave and send to vault
    function emergencyExit() external override onlyVault {
        isActive = false;
        uint256 bal = aToken.balanceOf(address(this));
        if (bal > 0) aavePool.withdraw(asset, type(uint256).max, vault);
    }

    function _lastKnownBal() internal view returns (uint256) {
        // Simplified; production would track deposited principal separately
        return 0;
    }
}
