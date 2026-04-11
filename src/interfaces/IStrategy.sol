// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IStrategy {
    function asset() external view returns (address);
    function vault() external view returns (address);
    function totalAssets() external view returns (uint256);
    function deposit(uint256 amount) external;
    function withdraw(uint256 amount) external returns (uint256);
    function harvest() external returns (uint256 profit);
    function emergencyExit() external;
    function isActive() external view returns (bool);
}
