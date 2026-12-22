// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// @dev Stands in for the Chainlink Functions router. Request IDs are 1, 2, 3...
contract MockRouter {
    uint256 private s_count;
    bytes public lastData;

    function sendRequest(uint64, bytes calldata data, uint16, uint32, bytes32) external returns (bytes32) {
        lastData = data;
        return bytes32(++s_count);
    }
}
