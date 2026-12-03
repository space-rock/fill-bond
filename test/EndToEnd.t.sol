// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {IDestinationSettler} from "../src/lib/Interfaces.sol";

/// @notice Whole system, local: Base escrow -> "Lasna" -> Unichain settler -> back.
contract EndToEndTest is Harness {
    function test_happy_path_single_solver_full_fill() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        _reserve(solverA, id, OUT_AMT);
        _fill(solverA, id, OUT_AMT);
        settle();

        assertEq(baseToken.balanceOf(solverA), IN_AMT, "payout = input");
        assertEq(uniToken.balanceOf(recipient), OUT_AMT);

        vm.warp(o.fillDeadline + 6);
        tick(0);

        assertEq(origin.refunded(id), 0, "refund = 0");
        assertTrue(origin.closedOut(id));
        assertEq(baseToken.balanceOf(address(origin)), 0);
        assertEq(uniToken.balanceOf(address(dest)), 0, "bond returned");
        assertEq(cbFailures, 0);
    }

    /// @dev order 1010 in / 1000 out. A reserves 400 + fills, B reserves 350 + fills, C reserves 250 and walks away.
    function test_three_solver_scenario() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 600);
        uint256 userBase0 = baseToken.balanceOf(user);
        uint256 a0 = uniToken.balanceOf(solverA);
        uint256 b0 = uniToken.balanceOf(solverB);
        uint256 c0 = uniToken.balanceOf(solverC);

        _reserve(solverA, id, 400e6);
        _reserve(solverB, id, 350e6);
        _reserve(solverC, id, 250e6);
        assertEq(uniToken.balanceOf(address(dest)), 100e6, "bonds held: 40 + 35 + 25");

        _fill(solverA, id, 400e6);
        _fill(solverB, id, 350e6);
        settle();

        // repayment on Base, per fill
        assertEq(baseToken.balanceOf(solverA), 404e6, "A repaid 404.00");
        assertEq(baseToken.balanceOf(solverB), 353.5e6, "B repaid 353.50");

        // deadline passes, Cron10 closes the order, C is slashed, user refunded
        vm.warp(o.fillDeadline + 6);
        tick(0);

        assertEq(uniToken.balanceOf(solverC), c0 - 25e6, "C slashed 25");
        assertEq(uniToken.balanceOf(solverA), a0 - 400e6, "A paid 400, bond back");
        assertEq(uniToken.balanceOf(solverB), b0 - 350e6, "B paid 350, bond back");
        assertEq(uniToken.balanceOf(recipient), 400e6 + 350e6 + 25e6, "recipient: fills + C's slash");
        assertEq(uniToken.balanceOf(address(dest)), 0, "dest holds nothing");

        assertEq(baseToken.balanceOf(user) - userBase0, 252.5e6, "user refunded 252.50");
        assertEq(baseToken.balanceOf(address(origin)), 0, "origin holds nothing");
        assertEq(cbFailures, 0);
    }

    /// @dev register callback is lost: the order must still close by deadline and the user gets everything back.
    function test_register_never_lands_then_blind_close_refunds_user() public noSilentFailures {
        Order memory o = _order(1, 600);
        bytes32 id = _open(o);
        _collectLogs();
        _pullCallbacks();
        deliverLog(0); // Lasna sees OrderOpened and requests register...
        for (uint256 i; i < cbq.length; ++i) {
            cbq[i].done = true; // ...but the callback never lands
        }

        vm.warp(o.fillDeadline + 6);
        tick(0);

        assertEq(baseToken.balanceOf(user), 1_000_000e6, "full refund");
        assertTrue(origin.closedOut(id));
        // a late register is a no-op
        vm.prank(UNI_PROXY);
        dest.register(address(reactive), id, recipient, address(uniToken), OUT_AMT, o.fillDeadline);
        (,,,,,,,, bool registered,) = dest.orders(id);
        assertFalse(registered);
    }

    function test_many_fills_one_order_pay_exactly() public noSilentFailures {
        (Order memory o, bytes32 id) = _openAndRegister(1, 3000);
        uint256 paid;
        for (uint256 i; i < 20; ++i) {
            _reserve(solverA, id, 10e6);
            _fill(solverA, id, 10e6);
            paid += 10e6 * IN_AMT / OUT_AMT;
        }
        settle();
        assertEq(baseToken.balanceOf(solverA), paid);
        vm.warp(o.fillDeadline + 6);
        tick(0);
        assertEq(origin.released(id) + origin.refunded(id), IN_AMT);
        assertEq(baseToken.balanceOf(address(origin)), 0);
        assertEq(cbFailures, 0);
    }

    function test_every_callback_requires_proxy_and_reactive_sender() public noSilentFailures {
        (, bytes32 id) = _openAndRegister(1, 600);
        bytes32 k = keccak256("k");
        address anyone = makeAddr("anyone");

        // not the proxy
        vm.startPrank(anyone);
        vm.expectRevert(_notProxy(anyone, BASE_PROXY));
        origin.release(address(reactive), id, k, solverA, 1);
        vm.expectRevert(_notProxy(anyone, BASE_PROXY));
        origin.refund(address(reactive), id, 1);
        vm.expectRevert(_notProxy(anyone, UNI_PROXY));
        dest.register(address(reactive), id, recipient, address(uniToken), OUT_AMT, 1);
        vm.expectRevert(_notProxy(anyone, UNI_PROXY));
        dest.close(address(reactive), id, 1);
        vm.expectRevert(_notProxy(anyone, UNI_PROXY));
        dest.replayFills(address(reactive), id, 1, 1);
        vm.stopPrank();

        // the proxy, but a reactive contract we did not authorise
        vm.startPrank(BASE_PROXY);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        origin.release(address(0xBEEF), id, k, solverA, 1);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        origin.refund(address(0xBEEF), id, 1);
        vm.stopPrank();

        vm.startPrank(UNI_PROXY);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        dest.register(address(0xBEEF), id, recipient, address(uniToken), OUT_AMT, 1);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        dest.close(address(0xBEEF), id, 1);
        vm.expectRevert(_wrongSender(address(0xBEEF)));
        dest.replayFills(address(0xBEEF), id, 1, 1);
        vm.stopPrank();
    }
}
