// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

/// @dev Stands in for the Chainlink Functions router. Request IDs are 1, 2, 3...
contract MockRouter {
    error GasLimitTooBig(uint32 limit);

    uint32 public constant MAX_CALLBACK_GAS = 300_000; // The real router's default for a subscription

    uint256 private s_count;
    bytes public lastData;

    function sendRequest(uint64, bytes calldata data, uint16, uint32 callbackGasLimit, bytes32)
        external
        returns (bytes32)
    {
        if (callbackGasLimit > MAX_CALLBACK_GAS) {
            revert GasLimitTooBig(MAX_CALLBACK_GAS);
        }
        lastData = data;
        return bytes32(++s_count);
    }
}
