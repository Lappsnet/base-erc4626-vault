// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {IStrategy} from "./interfaces/IStrategy.sol";

/// @title BaseVault — ERC4626 multi-strategy yield vault deployed on Base
/// @notice Users deposit ERC20 assets; the vault allocates funds across strategies to earn yield.
///         Performance fees are collected on harvested profits and sent to a fee collector.
contract BaseVault is ERC4626, AccessControl, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // ─────────────────────────────── Roles ───────────────────────────────────
    bytes32 public constant MANAGER_ROLE   = keccak256("MANAGER_ROLE");
    bytes32 public constant GUARDIAN_ROLE  = keccak256("GUARDIAN_ROLE");
    bytes32 public constant HARVESTER_ROLE = keccak256("HARVESTER_ROLE");

    // ─────────────────────────────── Constants ───────────────────────────────
    uint256 public constant MAX_BPS           = 10_000;
    uint256 public constant MAX_PERFORMANCE_FEE = 2_000; // 20%
    uint256 public constant MAX_MANAGEMENT_FEE  = 200;   // 2%
    uint256 public constant SECS_PER_YEAR       = 365 days;

    // ─────────────────────────────── State ───────────────────────────────────
    struct StrategyParams {
        uint256 activation;    // block timestamp of activation
        uint256 debtRatio;     // allocation weight in BPS (0–10000)
        uint256 totalDebt;     // total assets deployed to strategy
        uint256 totalGain;     // cumulative profits harvested
        uint256 totalLoss;     // cumulative losses reported
        bool    active;
    }

    address[]                               public strategies;
    mapping(address => StrategyParams)      public strategyParams;

    address public feeCollector;
    uint256 public performanceFee = 1_000; // 10% default
    uint256 public managementFee  = 100;   // 1% default
    uint256 public lastHarvest;

    uint256 public totalDebtRatio;    // sum of all strategy debtRatios
    uint256 public debtOutstanding;   // total assets deployed across strategies

    // ─────────────────────────────── Events ──────────────────────────────────
    event StrategyAdded(address indexed strategy, uint256 debtRatio);
    event StrategyRemoved(address indexed strategy);
    event StrategyDebtRatioUpdated(address indexed strategy, uint256 newRatio);
    event Harvested(address indexed strategy, uint256 profit, uint256 loss, uint256 fee);
    event FeeCollectorUpdated(address indexed newCollector);
    event PerformanceFeeUpdated(uint256 newFee);

    // ─────────────────────────────── Errors ──────────────────────────────────
    error StrategyAlreadyAdded();
    error StrategyNotFound();
    error DebtRatioExceeded();
    error InvalidFee();
    error ZeroAddress();
    error StaleOracle();
    error InsufficientBuffer();

    // ─────────────────────────────── Constructor ─────────────────────────────
    constructor(
        IERC20  _asset,
        string memory _name,
        string memory _symbol,
        address _feeCollector,
        address _admin
    ) ERC4626(_asset) ERC20(_name, _symbol) {
        if (_feeCollector == address(0) || _admin == address(0)) revert ZeroAddress();
        feeCollector = _feeCollector;
        lastHarvest  = block.timestamp;

        _grantRole(DEFAULT_ADMIN_ROLE, _admin);
        _grantRole(MANAGER_ROLE,       _admin);
        _grantRole(GUARDIAN_ROLE,      _admin);
        _grantRole(HARVESTER_ROLE,     _admin);
    }

    // ─────────────────────────────── ERC4626 overrides ───────────────────────

    function totalAssets() public view override returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) + debtOutstanding;
    }

    function _deposit(address caller, address receiver, uint256 assets, uint256 shares)
        internal override nonReentrant whenNotPaused
    {
        super._deposit(caller, receiver, assets, shares);
        _allocate();
    }

    function _withdraw(
        address caller,
        address receiver,
        address owner,
        uint256 assets,
        uint256 shares
    ) internal override nonReentrant whenNotPaused {
        _ensureLiquidity(assets);
        super._withdraw(caller, receiver, owner, assets, shares);
    }

    // ─────────────────────────────── Strategy management ─────────────────────

    /// @notice Add a new strategy to the vault with an initial debt ratio
    function addStrategy(address strategy, uint256 debtRatio)
        external onlyRole(MANAGER_ROLE)
    {
        if (strategy == address(0))                     revert ZeroAddress();
        if (strategyParams[strategy].activation != 0)  revert StrategyAlreadyAdded();
        if (totalDebtRatio + debtRatio > MAX_BPS)       revert DebtRatioExceeded();
        if (IStrategy(strategy).vault() != address(this)) revert StrategyNotFound();

        strategies.push(strategy);
        strategyParams[strategy] = StrategyParams({
            activation: block.timestamp,
            debtRatio:  debtRatio,
            totalDebt:  0,
            totalGain:  0,
            totalLoss:  0,
            active:     true
        });
        totalDebtRatio += debtRatio;

        emit StrategyAdded(strategy, debtRatio);
    }

    /// @notice Update a strategy's debt ratio
    function updateDebtRatio(address strategy, uint256 newRatio)
        external onlyRole(MANAGER_ROLE)
    {
        StrategyParams storage params = _getActiveStrategy(strategy);
        uint256 oldRatio = params.debtRatio;
        if (totalDebtRatio - oldRatio + newRatio > MAX_BPS) revert DebtRatioExceeded();

        totalDebtRatio    = totalDebtRatio - oldRatio + newRatio;
        params.debtRatio  = newRatio;

        emit StrategyDebtRatioUpdated(strategy, newRatio);
    }

    /// @notice Remove a strategy — pulls all funds back before deactivating
    function removeStrategy(address strategy) external onlyRole(MANAGER_ROLE) {
        StrategyParams storage params = _getActiveStrategy(strategy);

        if (params.totalDebt > 0) {
            uint256 withdrawn = IStrategy(strategy).withdraw(params.totalDebt);
            debtOutstanding  -= params.totalDebt;
            params.totalDebt  = 0;
            // slippage or loss accounting
            if (withdrawn < params.totalDebt) {
                params.totalLoss += params.totalDebt - withdrawn;
            }
        }

        totalDebtRatio -= params.debtRatio;
        params.active   = false;
        params.debtRatio = 0;

        emit StrategyRemoved(strategy);
    }

    // ─────────────────────────────── Harvest ─────────────────────────────────

    /// @notice Harvest all active strategies, collect performance fees, reallocate
    function harvestAll() external onlyRole(HARVESTER_ROLE) {
        uint256 mgmtFee = _collectManagementFee();
        for (uint256 i; i < strategies.length; ++i) {
            if (strategyParams[strategies[i]].active) {
                _harvestStrategy(strategies[i]);
            }
        }
        lastHarvest = block.timestamp;
        if (mgmtFee > 0) {
            _mint(feeCollector, convertToShares(mgmtFee));
        }
    }

    function _harvestStrategy(address strategy) internal {
        uint256 beforeBal = IERC20(asset()).balanceOf(address(this));
        uint256 profit    = IStrategy(strategy).harvest();
        uint256 afterBal  = IERC20(asset()).balanceOf(address(this));
        uint256 gain      = afterBal - beforeBal;

        uint256 fee;
        if (gain > 0) {
            fee = gain.mulDiv(performanceFee, MAX_BPS);
            if (fee > 0) _mint(feeCollector, convertToShares(fee));
            strategyParams[strategy].totalGain += gain - fee;
        }

        emit Harvested(strategy, profit, 0, fee);
    }

    // ─────────────────────────────── Internal helpers ────────────────────────

    function _allocate() internal {
        uint256 freeFunds = IERC20(asset()).balanceOf(address(this));
        if (freeFunds == 0) return;

        for (uint256 i; i < strategies.length; ++i) {
            address strat = strategies[i];
            StrategyParams storage p = strategyParams[strat];
            if (!p.active || p.debtRatio == 0) continue;

            uint256 target = totalAssets().mulDiv(p.debtRatio, MAX_BPS);
            if (target <= p.totalDebt) continue;

            uint256 toDeposit = target - p.totalDebt;
            toDeposit = Math.min(toDeposit, freeFunds);
            if (toDeposit == 0) continue;

            IERC20(asset()).safeApprove(strat, toDeposit);
            IStrategy(strat).deposit(toDeposit);
            p.totalDebt    += toDeposit;
            debtOutstanding += toDeposit;
            freeFunds       -= toDeposit;
        }
    }

    function _ensureLiquidity(uint256 needed) internal {
        uint256 available = IERC20(asset()).balanceOf(address(this));
        if (available >= needed) return;

        uint256 shortfall = needed - available;
        for (uint256 i = strategies.length; i > 0; --i) {
            address strat = strategies[i - 1];
            StrategyParams storage p = strategyParams[strat];
            if (!p.active || p.totalDebt == 0) continue;

            uint256 pull  = Math.min(shortfall, p.totalDebt);
            uint256 got   = IStrategy(strat).withdraw(pull);
            p.totalDebt   -= pull;
            debtOutstanding -= pull;

            if (got >= shortfall) return;
            shortfall -= got;
        }

        if (IERC20(asset()).balanceOf(address(this)) < needed) revert InsufficientBuffer();
    }

    function _collectManagementFee() internal view returns (uint256) {
        uint256 elapsed = block.timestamp - lastHarvest;
        return totalAssets().mulDiv(managementFee * elapsed, MAX_BPS * SECS_PER_YEAR);
    }

    function _getActiveStrategy(address strategy)
        internal view returns (StrategyParams storage p)
    {
        p = strategyParams[strategy];
        if (!p.active) revert StrategyNotFound();
    }

    // ─────────────────────────────── Admin ───────────────────────────────────

    function setFeeCollector(address newCollector) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (newCollector == address(0)) revert ZeroAddress();
        feeCollector = newCollector;
        emit FeeCollectorUpdated(newCollector);
    }

    function setPerformanceFee(uint256 newFee) external onlyRole(MANAGER_ROLE) {
        if (newFee > MAX_PERFORMANCE_FEE) revert InvalidFee();
        performanceFee = newFee;
        emit PerformanceFeeUpdated(newFee);
    }

    function setManagementFee(uint256 newFee) external onlyRole(MANAGER_ROLE) {
        if (newFee > MAX_MANAGEMENT_FEE) revert InvalidFee();
        managementFee = newFee;
    }

    function pause()   external onlyRole(GUARDIAN_ROLE) { _pause(); }
    function unpause() external onlyRole(GUARDIAN_ROLE) { _unpause(); }

    function emergencyExitAll() external onlyRole(GUARDIAN_ROLE) {
        for (uint256 i; i < strategies.length; ++i) {
            if (strategyParams[strategies[i]].active) {
                IStrategy(strategies[i]).emergencyExit();
                debtOutstanding -= strategyParams[strategies[i]].totalDebt;
                strategyParams[strategies[i]].totalDebt = 0;
            }
        }
        _pause();
    }
}
