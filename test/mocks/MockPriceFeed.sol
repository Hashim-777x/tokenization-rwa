// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// @dev Stands in for a Chainlink price feed with 8 decimals.
contract MockPriceFeed {
    int256 private s_price;
    uint256 private s_updatedAt;

    function set(int256 price, uint256 updatedAt) external {
        s_price = price;
        s_updatedAt = updatedAt;
    }

    function latestRoundData() external view returns (uint80, int256, uint256, uint256, uint80) {
        return (1, s_price, s_updatedAt, s_updatedAt, 1);
    }
}
