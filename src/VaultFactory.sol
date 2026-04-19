// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {BaseVault} from "./BaseVault.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

/// @title VaultFactory — deploys and tracks BaseVault instances
contract VaultFactory is AccessControl {
    bytes32 public constant FACTORY_ADMIN = keccak256("FACTORY_ADMIN");

    address[] public vaults;
    mapping(address => bool) public isVault;

    event VaultCreated(address indexed vault, address indexed asset, string name);

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(FACTORY_ADMIN, admin);
    }

    function createVault(
        address asset,
        string calldata name,
        string calldata symbol,
        address feeCollector
    ) external onlyRole(FACTORY_ADMIN) returns (address vault) {
        vault = address(new BaseVault(IERC20(asset), name, symbol, feeCollector, msg.sender));
        vaults.push(vault);
        isVault[vault] = true;
        emit VaultCreated(vault, asset, name);
    }

    function vaultCount() external view returns (uint256) {
        return vaults.length;
    }
}
