// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {BaseVault} from "../src/BaseVault.sol";
import {AaveV3Strategy} from "../src/strategies/AaveV3Strategy.sol";
import {ChainlinkOracle} from "../src/ChainlinkOracle.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";

/// @dev Base mainnet addresses
contract DeployBase is Script {
    // Base mainnet USDC
    address constant USDC         = 0x833589fCD6eDb6E08f4c7C32D4f71b54bdA02913;
    // Aave V3 on Base
    address constant AAVE_POOL    = 0xA238Dd80C259a72e81d7e4664a9801593F98d1c5;
    address constant AAVE_REWARDS = 0x921949Bb77F8C905C43B40a61B53B285Abb93F8c;
    address constant AAVE_AUSDC   = 0x4e65fE4DbA92790696d040ac24Aa414708F5c0AB;

    // Chainlink USDC/USD on Base
    address constant USDC_USD_FEED = 0x7e860098F58bBFC8648a4311b374B1D669a2bc9b;

    function run() external {
        address deployer      = msg.sender;
        address feeCollector  = vm.envAddress("FEE_COLLECTOR");

        vm.startBroadcast();

        // 1. Deploy oracle
        ChainlinkOracle oracle = new ChainlinkOracle(deployer);
        oracle.registerFeed(USDC, USDC_USD_FEED, 1 hours);
        console2.log("Oracle deployed:", address(oracle));

        // 2. Deploy vault
        BaseVault vault = new BaseVault(
            IERC20(USDC),
            "Base Yield Vault USDC",
            "byvUSDC",
            feeCollector,
            deployer
        );
        console2.log("Vault deployed:", address(vault));

        // 3. Deploy Aave strategy
        AaveV3Strategy aaveStrat = new AaveV3Strategy(
            USDC, address(vault), AAVE_POOL, AAVE_REWARDS, AAVE_AUSDC
        );
        console2.log("AaveV3Strategy deployed:", address(aaveStrat));

        // 4. Wire up — 80% allocation to Aave
        vault.addStrategy(address(aaveStrat), 8_000);

        vm.stopBroadcast();

        console2.log("\n=== Deployment complete ===");
        console2.log("Network:  Base Mainnet");
        console2.log("Asset:    USDC", USDC);
        console2.log("Vault:   ", address(vault));
        console2.log("Strategy:", address(aaveStrat));
    }
}
