// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

/// @notice Events + callback entrypoints of the Base Sepolia escrow.
interface IOriginSettler {
    /// @dev Flat on purpose: Lasna decodes it cheaply. topic1=orderId, topic2=user.
    event OrderOpened(
        bytes32 indexed orderId,
        address indexed user,
        uint256 inputAmount,
        uint256 outputAmount,
        address recipient,
        address outputToken,
        uint32 fillDeadline
    );
    event Released(bytes32 indexed orderId, bytes32 indexed fillKey, address indexed solverRepay, uint256 amount);
    event Refunded(bytes32 indexed orderId, address indexed user, uint256 amount);

    function release(address reactive_, bytes32 orderId, bytes32 fillKey, address solverRepay, uint256 amount) external;
    function refund(address reactive_, bytes32 orderId, uint256 amount) external;
    /// @notice Owner-only re-emit of `OrderOpened` so a reactive contract that missed it can learn the order.
    function reannounce(bytes32 orderId) external;
}

/// @notice Events + callback entrypoints of the Unichain Sepolia settler.
interface IDestinationSettler {
    event OrderRegistered(bytes32 indexed orderId, address recipient, address outputToken, uint256 outputAmount, uint32 fillDeadline);
    event Reserved(bytes32 indexed orderId, address indexed solver, uint256 amount, uint256 bond, uint32 expiry);
    /// @dev topic1=orderId, topic2=solver; data=(amount, repayOnOrigin, fillSeq)
    event Filled(bytes32 indexed orderId, address indexed solver, uint256 amount, address repayOnOrigin, uint256 fillSeq);
    /// @dev Same data layout as `Filled`, re-emitted from stored fill records on request from the reactive contract.
    event FillReplayed(bytes32 indexed orderId, uint256 amount, address repayOnOrigin, uint256 fillSeq);
    event Slashed(bytes32 indexed orderId, address indexed solver, uint256 amount);
    /// @dev topic1=orderId; data=(filledTotal, fillCount, slashedTotal)
    event OrderClosed(bytes32 indexed orderId, uint256 filledTotal, uint256 fillCount, uint256 slashedTotal);

    function register(
        address reactive_,
        bytes32 orderId,
        address recipient,
        address outputToken,
        uint256 outputAmount,
        uint32 fillDeadline
    ) external;
    function close(address reactive_, bytes32 orderId, uint32 fillDeadline) external;
    function replayFills(address reactive_, bytes32 orderId, uint256 fromSeq, uint256 maxCount) external;
}
