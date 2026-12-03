// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IDestinationSettler} from "./lib/Interfaces.sol";

/// @title DestinationSettler (Unichain Sepolia)
/// @notice Authority on fills: reservations with bonds, exclusivity, overfill cap, deadlines, slashing.
contract DestinationSettler is IDestinationSettler, AbstractCallback, ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant BOND_BPS = 1000; // 10%
    uint32 public constant RESERVATION_WINDOW = 30;
    uint256 public constant MAX_SOLVERS = 8; // concurrent reservations per order; settled ones free their slot
    uint256 public constant MIN_RESERVATION_BPS = 100; // a reservation must cover at least 1% of the order (or all that is left)
    uint256 public constant MAX_REPLAY = 25; // fills re-emitted per replayFills callback

    struct OrderState {
        address recipient;
        address outputToken;
        uint256 outputAmount;
        uint32 fillDeadline;
        uint256 reservedTotal;
        uint256 filledTotal;
        uint256 fillCount;
        uint256 slashedTotal;
        bool registered;
        bool closed;
    }

    struct Reservation {
        uint256 amount; // reserved and still counted against reservedTotal
        uint256 filled;
        uint256 bond; // original bond
        uint256 bondLeft; // not yet returned or slashed
        uint32 expiry;
        bool active;
    }

    /// @dev One packed slot per fill so a lost `Filled` event can be replayed. amount is capped at uint96.
    struct FillRec {
        address repay;
        uint96 amount;
    }

    mapping(bytes32 => OrderState) public orders;
    mapping(bytes32 => mapping(uint256 => FillRec)) public fills; // orderId => fillSeq => record
    mapping(bytes32 => mapping(address => Reservation)) public reservations;
    mapping(bytes32 => address[]) internal _solvers;
    mapping(bytes32 => mapping(address => bool)) internal _isSolver;

    error NotRegistered();
    error OrderClosedAlready();
    error PastDeadline();
    error Overbooked();
    error ReservationActive();
    error TooManySolvers();
    error NoReservation();
    error ReservationExpired();
    error Overfill();
    error ZeroAmount();
    error ZeroRepay();
    error ReservationTooSmall();
    error ZeroBond();
    error AmountTooLarge();

    constructor(IPayable callbackProxy_, address callbackSender_)
        payable
        AbstractCallback(callbackProxy_, callbackSender_)
    {}

    // ---------------------------------------------------------------- callbacks

    function register(
        address reactive_,
        bytes32 orderId,
        address recipient,
        address outputToken,
        uint256 outputAmount,
        uint32 fillDeadline
    ) external onlyServiceProvider onlyCallbackSender(reactive_) {
        OrderState storage s = orders[orderId];
        if (s.registered || s.closed) return; // idempotent; a late register after a blind close is a no-op
        s.registered = true;
        s.recipient = recipient;
        s.outputToken = outputToken;
        s.outputAmount = outputAmount;
        s.fillDeadline = fillDeadline;
        emit OrderRegistered(orderId, recipient, outputToken, outputAmount, fillDeadline);
    }

    /// @notice Never reverts when early or already closed, so a Lasna/Unichain clock mismatch only causes a retry.
    /// @param fillDeadline Used only when `register` never landed (blind close, zero fills).
    function close(address reactive_, bytes32 orderId, uint32 fillDeadline)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
        nonReentrant
    {
        OrderState storage s = orders[orderId];
        if (s.closed) {
            // Re-announce, state-free: a reactive contract that missed OrderClosed (it was out of funds) keeps
            // retrying close() from Cron and needs the event again to move on.
            emit OrderClosed(orderId, s.filledTotal, s.fillCount, s.slashedTotal);
            return;
        }
        uint32 dl = s.registered ? s.fillDeadline : fillDeadline;
        if (block.timestamp <= dl) return;

        _sweepExpired(orderId);
        s.closed = true;
        if (!s.registered) s.fillDeadline = dl;
        emit OrderClosed(orderId, s.filledTotal, s.fillCount, s.slashedTotal);
    }

    /// @notice Re-emit stored fills as `FillReplayed`. Callback only: an open replay would let anyone force billed
    /// reactions on Lasna. Never reverts on an out-of-range request.
    function replayFills(address reactive_, bytes32 orderId, uint256 fromSeq, uint256 maxCount)
        external
        onlyServiceProvider
        onlyCallbackSender(reactive_)
    {
        uint256 count = orders[orderId].fillCount;
        if (maxCount > MAX_REPLAY) maxCount = MAX_REPLAY;
        if (fromSeq == 0) fromSeq = 1;
        uint256 end = fromSeq + maxCount;
        if (end > count + 1) end = count + 1;
        for (uint256 seq = fromSeq; seq < end; ++seq) {
            FillRec memory f = fills[orderId][seq];
            emit FillReplayed(orderId, f.amount, f.repay, seq);
        }
    }

    // ------------------------------------------------------------------ solvers

    function reserve(bytes32 orderId, uint256 amount) external nonReentrant {
        OrderState storage s = orders[orderId];
        if (!s.registered) revert NotRegistered();
        if (s.closed) revert OrderClosedAlready();
        if (block.timestamp > s.fillDeadline) revert PastDeadline();
        if (amount == 0) revert ZeroAmount();

        _sweepExpired(orderId);

        Reservation storage r = reservations[orderId][msg.sender];
        if (r.active) revert ReservationActive();
        uint256 capacity = s.outputAmount - s.reservedTotal;
        if (amount > capacity) revert Overbooked();
        // Without a floor, slots could be held for free (a 10% bond of a few base units rounds to nothing).
        if (amount < (s.outputAmount * MIN_RESERVATION_BPS) / 10_000 && amount != capacity) revert ReservationTooSmall();

        if (!_isSolver[orderId][msg.sender]) {
            if (_solvers[orderId].length >= MAX_SOLVERS) revert TooManySolvers();
            _isSolver[orderId][msg.sender] = true;
            _solvers[orderId].push(msg.sender);
        }

        uint256 bond = (amount * BOND_BPS) / 10_000;
        if (bond == 0) revert ZeroBond();
        uint32 expiry = uint32(block.timestamp) + RESERVATION_WINDOW;
        if (expiry > s.fillDeadline) expiry = s.fillDeadline;

        s.reservedTotal += amount;
        r.amount = amount;
        r.filled = 0;
        r.bond = bond;
        r.bondLeft = bond;
        r.expiry = expiry;
        r.active = true;

        if (bond > 0) IERC20(s.outputToken).safeTransferFrom(msg.sender, address(this), bond);
        emit Reserved(orderId, msg.sender, amount, bond, expiry);
    }

    function fill(bytes32 orderId, uint256 amount, address repayOnOrigin) external nonReentrant {
        OrderState storage s = orders[orderId];
        if (!s.registered) revert NotRegistered();
        if (s.closed) revert OrderClosedAlready();
        if (block.timestamp > s.fillDeadline) revert PastDeadline();
        if (amount == 0) revert ZeroAmount();
        // Base cannot pay a zero address: its release would revert forever and Lasna would keep retrying it.
        if (repayOnOrigin == address(0)) revert ZeroRepay();

        Reservation storage r = reservations[orderId][msg.sender];
        if (!r.active) revert NoReservation();
        if (block.timestamp > r.expiry) revert ReservationExpired();
        if (r.filled + amount > r.amount) revert Overfill();

        if (amount > type(uint96).max) revert AmountTooLarge();
        r.filled += amount;
        s.filledTotal += amount;
        uint256 seq = ++s.fillCount;
        fills[orderId][seq] = FillRec({repay: repayOnOrigin, amount: uint96(amount)});

        uint256 bondBack;
        if (r.filled == r.amount) {
            bondBack = r.bondLeft; // exact: last fill returns the remainder
            r.active = false;
        } else {
            bondBack = (r.bond * amount) / r.amount;
            if (bondBack > r.bondLeft) bondBack = r.bondLeft;
        }
        r.bondLeft -= bondBack;

        IERC20 token = IERC20(s.outputToken);
        token.safeTransferFrom(msg.sender, s.recipient, amount);
        if (bondBack > 0) token.safeTransfer(msg.sender, bondBack);

        emit Filled(orderId, msg.sender, amount, repayOnOrigin, seq);
    }

    /// @notice Anyone may sweep expired reservations; compensation goes to the order recipient.
    function sweep(bytes32 orderId) external nonReentrant {
        _sweepExpired(orderId);
    }

    // ------------------------------------------------------------------ internal

    /// @dev Slash every expired reservation's unfilled remainder to the recipient and free its capacity. Also frees the
    ///      solver slot of every reservation that is no longer active (filled in full, or just swept), so the
    ///      MAX_SOLVERS cap only ever counts live reservations.
    function _sweepExpired(bytes32 orderId) internal {
        OrderState storage s = orders[orderId];
        address[] storage list = _solvers[orderId];
        uint256 i = list.length;
        while (i > 0) {
            --i;
            address solver = list[i];
            Reservation storage r = reservations[orderId][solver];
            if (r.active && block.timestamp > r.expiry) {
                uint256 remaining = r.amount - r.filled;
                uint256 slash = r.bondLeft;
                s.reservedTotal -= remaining;
                r.amount = r.filled;
                r.bondLeft = 0;
                r.active = false;
                s.slashedTotal += slash;
                if (slash > 0) IERC20(s.outputToken).safeTransfer(s.recipient, slash);
                emit Slashed(orderId, solver, slash);
            }
            if (!r.active) {
                list[i] = list[list.length - 1];
                list.pop();
                _isSolver[orderId][solver] = false;
            }
        }
    }

    function solversOf(bytes32 orderId) external view returns (address[] memory) {
        return _solvers[orderId];
    }

    /// @notice Settle callback debt from this contract's own balance.
    function coverDebt() external {
        _coverDebt();
    }
}
