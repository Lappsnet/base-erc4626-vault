// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPriceOracle {
    function getPrice(address asset) external view returns (uint256 price, uint8 decimals);
    function isStale(address asset) external view returns (bool);
}
