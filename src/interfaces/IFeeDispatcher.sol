// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IFeeDispatcher {
    function dispatchFee(bytes32 batchHash, uint256 fee) external returns (bool success);

    function dispatchLedgerFee(bytes32 sourceId, uint256 fee) external payable returns (bool success);
}
