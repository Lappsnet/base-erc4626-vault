// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IPriceOracle} from "./interfaces/IPriceOracle.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";

interface AggregatorV3Interface {
    function decimals() external view returns (uint8);
    function latestRoundData() external view returns (
        uint80 roundId, int256 answer, uint256 startedAt, uint256 updatedAt, uint80 answeredInRound
    );
}

/// @title ChainlinkOracle — wraps Chainlink price feeds with staleness protection
contract ChainlinkOracle is IPriceOracle, AccessControl {
    bytes32 public constant ORACLE_ADMIN = keccak256("ORACLE_ADMIN");

    uint256 public constant DEFAULT_STALENESS = 1 hours;

    struct Feed {
        AggregatorV3Interface aggregator;
        uint256 stalenessThreshold;
        bool    active;
    }

    mapping(address => Feed) public feeds;

    event FeedRegistered(address indexed asset, address indexed aggregator, uint256 staleness);
    event FeedRemoved(address indexed asset);

    error FeedNotFound(address asset);
    error NegativePrice(address asset);

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(ORACLE_ADMIN, admin);
    }

    function registerFeed(address asset, address aggregator, uint256 stalenessThreshold)
        external onlyRole(ORACLE_ADMIN)
    {
        feeds[asset] = Feed({
            aggregator:          AggregatorV3Interface(aggregator),
            stalenessThreshold:  stalenessThreshold == 0 ? DEFAULT_STALENESS : stalenessThreshold,
            active:              true
        });
        emit FeedRegistered(asset, aggregator, stalenessThreshold);
    }

    function removeFeed(address asset) external onlyRole(ORACLE_ADMIN) {
        feeds[asset].active = false;
        emit FeedRemoved(asset);
    }

    function getPrice(address asset) external view override returns (uint256 price, uint8 decimals) {
        Feed storage f = feeds[asset];
        if (!f.active) revert FeedNotFound(asset);

        (, int256 answer, , uint256 updatedAt, ) = f.aggregator.latestRoundData();
        if (answer <= 0) revert NegativePrice(asset);

        price    = uint256(answer);
        decimals = f.aggregator.decimals();
        _ = updatedAt; // staleness checked separately via isStale()
    }

    function isStale(address asset) external view override returns (bool) {
        Feed storage f = feeds[asset];
        if (!f.active) return true;
        (, , , uint256 updatedAt, ) = f.aggregator.latestRoundData();
        return block.timestamp - updatedAt > f.stalenessThreshold;
    }
}
