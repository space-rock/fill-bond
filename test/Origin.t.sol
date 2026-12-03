// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness, MockSystem} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {OriginSettler} from "../src/OriginSettler.sol";
import {IOriginSettler} from "../src/lib/Interfaces.sol";
import {AbstractPayer} from "@reactive/src/base/AbstractPayer.sol";
import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";

contract OriginTest is Harness {
    address internal repay = makeAddr("repay");

    function _opened() internal returns (Order memory o, bytes32 id) {
        o = _order(1, 600);
        id = _open(o);
    }

    // ------------------------------------------------------------------ open

    function test_open_escrows_and_emits() public noSilentFailures {
        Order memory o = _order(1, 600);
        vm.expectEmit(false, true, false, false, address(origin));
        emit IOriginSettler.OrderOpened(bytes32(0), user, IN_AMT, OUT_AMT, recipient, address(uniToken), o.fillDeadline);
        bytes32 id = _open(o);
        assertEq(baseToken.balanceOf(address(origin)), IN_AMT);
        assertEq(origin.deposited(id), IN_AMT);
    }

    function test_open_rejects_short_window() public noSilentFailures {
        Order memory o = _order(1, 30);
        vm.prank(user);
        vm.expectRevert(OriginSettler.BadOrder.selector);
        origin.open(o);
    }

    function test_open_rejects_foreign_user() public noSilentFailures {
        Order memory o = _order(1, 600);
        vm.prank(solverA);
        vm.expectRevert(OriginSettler.BadOrder.selector);
        origin.open(o);
    }

    function test_open_rejects_duplicate() public noSilentFailures {
        Order memory o = _order(1, 600);
        _open(o);
        vm.prank(user);
        vm.expectRevert(OriginSettler.OrderExists.selector);
        origin.open(o);
    }

    // --------------------------------------------------------------- release

    function test_release_pays_solver_once_per_fillKey() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.startPrank(BASE_PROXY);
        origin.release(address(reactive), id, keccak256("k1"), repay, 400e6);
        origin.release(address(reactive), id, keccak256("k1"), repay, 400e6); // duplicate: no-op
        vm.stopPrank();
        assertEq(baseToken.balanceOf(repay), 400e6);
        assertEq(origin.released(id), 400e6);
    }

    function test_release_reverts_when_not_proxy() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.expectRevert(_notProxy(address(this), BASE_PROXY));
        origin.release(address(reactive), id, keccak256("k"), repay, 1);
    }

    function test_release_reverts_for_wrong_callback_sender() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.prank(BASE_PROXY);
        vm.expectRevert(
            abi.encodeWithSelector(AbstractCallback.CallbackNotAuthorized.selector, address(0xBEEF), address(reactive))
        );
        origin.release(address(0xBEEF), id, keccak256("k"), repay, 1);
    }

    function test_release_cannot_exceed_deposit() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.startPrank(BASE_PROXY);
        origin.release(address(reactive), id, keccak256("a"), repay, IN_AMT);
        vm.expectRevert(abi.encodeWithSelector(OriginSettler.OverRelease.selector, 1, 0));
        origin.release(address(reactive), id, keccak256("b"), repay, 1);
        vm.stopPrank();
    }

    function test_release_unknown_order_reverts() public noSilentFailures {
        vm.prank(BASE_PROXY);
        vm.expectRevert(OriginSettler.UnknownOrder.selector);
        origin.release(address(reactive), keccak256("nope"), keccak256("k"), repay, 1);
    }

    // ---------------------------------------------------------------- refund

    function test_refund_once_and_invariant() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.startPrank(BASE_PROXY);
        origin.release(address(reactive), id, keccak256("a"), repay, 700e6);
        origin.refund(address(reactive), id, IN_AMT - 700e6);
        origin.refund(address(reactive), id, 1); // second refund: no-op
        vm.stopPrank();
        assertEq(baseToken.balanceOf(user), 1_000_000e6 - IN_AMT + (IN_AMT - 700e6));
        assertEq(origin.refunded(id), IN_AMT - 700e6);
        assertEq(baseToken.balanceOf(address(origin)), 0);
    }

    function test_refund_cannot_exceed_remaining() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.startPrank(BASE_PROXY);
        origin.release(address(reactive), id, keccak256("a"), repay, 700e6);
        // 310.00 is left; asking for one more must hit the guard, not merely run out of tokens
        vm.expectRevert(abi.encodeWithSelector(OriginSettler.OverRelease.selector, IN_AMT - 700e6 + 1, IN_AMT - 700e6));
        origin.refund(address(reactive), id, IN_AMT - 700e6 + 1);
        vm.stopPrank();
    }

    function test_refund_unauthorized_reverts() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.expectRevert(_notProxy(address(this), BASE_PROXY));
        origin.refund(address(reactive), id, 1);
        vm.prank(BASE_PROXY);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        origin.refund(address(0xBEEF), id, 1);
    }

    // -------------------------------------------------------------- coverDebt

    function test_coverDebt_pays_proxy_from_balance() public noSilentFailures {
        MockSystem(payable(BASE_PROXY)).setDebt(address(origin), 0.01 ether);
        vm.deal(address(origin), 1 ether);
        origin.coverDebt();
        assertEq(MockSystem(payable(BASE_PROXY)).paid(address(origin)), 0.01 ether);
    }

    // -------------------------------------------------------------- reannounce

    function test_reannounce_owner_only_with_cooldown() public noSilentFailures {
        (Order memory o, bytes32 id) = _opened();
        vm.expectEmit(true, true, false, true, address(origin));
        emit IOriginSettler.OrderOpened(id, user, IN_AMT, OUT_AMT, recipient, address(uniToken), o.fillDeadline);
        vm.prank(user);
        origin.reannounce(id);

        vm.prank(user);
        vm.expectRevert(OriginSettler.TooSoon.selector);
        origin.reannounce(id);

        vm.warp(block.timestamp + 301);
        vm.prank(user);
        origin.reannounce(id);
    }

    function test_reannounce_rejects_strangers_unknown_and_settled_orders() public noSilentFailures {
        (, bytes32 id) = _opened();
        vm.prank(solverA);
        vm.expectRevert(OriginSettler.NotEscrowOwner.selector);
        origin.reannounce(id);

        vm.prank(user);
        vm.expectRevert(OriginSettler.NotEscrowOwner.selector);
        origin.reannounce(keccak256("unknown"));

        vm.prank(BASE_PROXY);
        origin.refund(address(reactive), id, IN_AMT);
        vm.prank(user);
        vm.expectRevert(OriginSettler.NotEscrowOwner.selector);
        origin.reannounce(id); // already settled
    }

    function test_duplicate_release_and_refund_reemit_receipts_without_moving_funds() public noSilentFailures {
        (, bytes32 id) = _opened();
        bytes32 k = keccak256("k1");
        vm.startPrank(BASE_PROXY);
        origin.release(address(reactive), id, k, repay, 400e6);
        origin.refund(address(reactive), id, 100e6);

        vm.expectEmit(true, true, true, true, address(origin));
        emit IOriginSettler.Released(id, k, repay, 400e6);
        origin.release(address(reactive), id, k, repay, 400e6);

        vm.expectEmit(true, true, false, true, address(origin));
        emit IOriginSettler.Refunded(id, user, 100e6);
        origin.refund(address(reactive), id, 999e6); // ignored: first refund wins
        vm.stopPrank();

        assertEq(baseToken.balanceOf(repay), 400e6);
        assertEq(origin.released(id), 400e6);
        assertEq(origin.refunded(id), 100e6);
    }

    // ------------------------------------------------- amounts are capped at uint128 (F1)

    /// Lasna multiplies fill * inputAmount with checked arithmetic. Unbounded amounts would let anyone open an order whose
    /// every Filled reaction reverts (and is still billed). Capping both at uint128 makes that product impossible to overflow.
    function test_F1_open_rejects_amounts_above_uint128() public noSilentFailures {
        Order memory o = _order(1, 600);
        o.inputAmount = uint256(type(uint128).max) + 1;
        baseToken.mint(user, o.inputAmount);
        vm.prank(user);
        vm.expectRevert(OriginSettler.AmountTooLarge.selector);
        origin.open(o);

        Order memory p = _order(2, 600);
        p.outputAmount = uint256(type(uint128).max) + 1;
        vm.prank(user);
        vm.expectRevert(OriginSettler.AmountTooLarge.selector);
        origin.open(p);
    }

    function test_F1_open_accepts_exactly_uint128_max() public noSilentFailures {
        Order memory o = _order(3, 600);
        o.inputAmount = type(uint128).max;
        o.outputAmount = type(uint128).max;
        baseToken.mint(user, type(uint128).max);
        bytes32 id = _open(o);
        assertEq(origin.deposited(id), type(uint128).max);
    }
}

