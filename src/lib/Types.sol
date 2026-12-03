// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice ERC-7683-inspired order (OnchainCrossChainOrder-like). Not ERC-7683 compliant.
struct Order {
    address user; // depositor on Base
    address inputToken; // MockUSDC on Base
    uint256 inputAmount; // escrowed, e.g. 1010e6
    address outputToken; // MockUSDC on Unichain
    uint256 outputAmount; // requested, e.g. 1000e6
    address recipient; // receives output (and slash compensation) on Unichain
    uint32 fillDeadline; // unix ts; fills accepted while block.timestamp <= fillDeadline
    uint256 nonce;
}

library OrderLib {
    /// @dev orderId = keccak256(abi.encode(block.chainid, originSettler, order))
    function id(Order memory o, uint256 chainId, address originSettler) internal pure returns (bytes32) {
        return keccak256(abi.encode(chainId, originSettler, o));
    }

    /// @dev Deterministic payout rule shared by Lasna, Base and tests: floor(fill * in / out).
    function payout(uint256 fillAmt, uint256 inputAmount, uint256 outputAmount) internal pure returns (uint256) {
        return (fillAmt * inputAmount) / outputAmount;
    }
}
