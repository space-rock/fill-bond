// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Order, OrderLib} from "./lib/Types.sol";
import {IOriginSettler} from "./lib/Interfaces.sol";

/// @title OriginSettler (Base Sepolia)
/// @notice Escrows the user's input. Reactive (Lasna) triggers `release` per fill and `refund` after close.
/// @dev Keeps its own books: released + refunded <= deposited for every order, whatever Lasna says.
contract OriginSettler is IOriginSettler, AbstractCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using OrderLib for Order;

    uint32 public constant MIN_WINDOW = 60;
    uint32 public constant REANNOUNCE_COOLDOWN = 300;

    mapping(bytes32 => Order) public orders;
    mapping(bytes32 => uint256) public deposited;
    mapping(bytes32 => uint256) public released;
    mapping(bytes32 => uint256) public refunded;
    mapping(bytes32 => bool) public closedOut;
    mapping(bytes32 => bool) public paid; // fillKey => already released
    mapping(bytes32 => uint32) public lastAnnounce;

    error BadOrder();
    error OrderExists();
    error UnknownOrder();
    error OverRelease(uint256 requested, uint256 available);
    error NotEscrowOwner();
    error TooSoon();
    error AmountTooLarge();

    constructor(IPayable callbackProxy_, address callbackSender_)
        payable
        AbstractCallback(callbackProxy_, callbackSender_)
    {}

    function open(Order calldata o) external nonReentrant returns (bytes32 orderId) {
        if (
            o.user != msg.sender || o.inputAmount == 0 || o.outputAmount == 0 || o.recipient == address(0)
                || o.fillDeadline <= block.timestamp + MIN_WINDOW
        ) revert BadOrder();
        // Lasna computes fill * inputAmount with checked arithmetic. Capping both amounts at uint128 (and any fill at uint96)
        // makes that product impossible to overflow, so no order can make a reaction revert (it would still be billed).
        if (o.inputAmount > type(uint128).max || o.outputAmount > type(uint128).max) revert AmountTooLarge();
        orderId = o.id(block.chainid, address(this));
        if (deposited[orderId] != 0) revert OrderExists();

        orders[orderId] = o;
        deposited[orderId] = o.inputAmount;
        IERC20(o.inputToken).safeTransferFrom(msg.sender, address(this), o.inputAmount);

        emit OrderOpened(orderId, o.user, o.inputAmount, o.outputAmount, o.recipient, o.outputToken, o.fillDeadline);
    }

    /// @notice Order owner only: re-emit OrderOpened so a reactive contract that missed it (it was out of funds)
    /// can register the order. Owner-only so it cannot be used to force billed reactions on Lasna.
    function reannounce(bytes32 orderId) external {
        Order storage o = orders[orderId];
        if (o.user != msg.sender || deposited[orderId] == 0 || closedOut[orderId]) revert NotEscrowOwner();
        uint32 last = lastAnnounce[orderId];
        if (last != 0 && block.timestamp < uint256(last) + REANNOUNCE_COOLDOWN) revert TooSoon();
        lastAnnounce[orderId] = uint32(block.timestamp);
        emit OrderOpened(orderId, o.user, o.inputAmount, o.outputAmount, o.recipient, o.outputToken, o.fillDeadline);
    }

    /// @notice Repay a solver for one fill. Idempotent per fillKey.
    function release(address reactive_, bytes32 orderId, bytes32 fillKey, address solverRepay, uint256 amount)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
        nonReentrant
    {
        if (paid[fillKey]) {
            // Duplicate (a retry because our receipt was lost): no state change, but re-emit the receipt so Lasna can stop retrying.
            emit Released(orderId, fillKey, solverRepay, amount);
            return;
        }
        uint256 dep = deposited[orderId];
        if (dep == 0) revert UnknownOrder();
        uint256 used = released[orderId] + refunded[orderId];
        if (used + amount > dep) revert OverRelease(amount, dep - used);

        paid[fillKey] = true;
        released[orderId] += amount;
        IERC20(orders[orderId].inputToken).safeTransfer(solverRepay, amount);
        emit Released(orderId, fillKey, solverRepay, amount);
    }

    /// @notice Return the unfilled remainder to the user. Once per order.
    function refund(address reactive_, bytes32 orderId, uint256 amount)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
        nonReentrant
    {
        if (closedOut[orderId]) {
            emit Refunded(orderId, orders[orderId].user, refunded[orderId]); // receipt again; no state change
            return;
        }
        uint256 dep = deposited[orderId];
        if (dep == 0) revert UnknownOrder();
        uint256 used = released[orderId] + refunded[orderId];
        if (used + amount > dep) revert OverRelease(amount, dep - used);

        closedOut[orderId] = true;
        refunded[orderId] = amount;
        Order storage o = orders[orderId];
        if (amount > 0) IERC20(o.inputToken).safeTransfer(o.user, amount);
        emit Refunded(orderId, o.user, amount);
    }

    /// @notice Settle callback debt from this contract's own balance.
    function coverDebt() external {
        _coverDebt();
    }
}
