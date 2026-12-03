// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Vm} from "forge-std/Vm.sol";
import {Harness} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";

/// @notice Deterministic pins on every deadline boundary and ordering of checks in the settlers. These used to be caught
/// only by accident (a fuzz that happened to land on them), which the mutation check exposed.
contract BoundariesTest is Harness {
    bytes32 internal id;
    Order internal ord;
    bytes32 internal constant SLASHED = keccak256("Slashed(bytes32,address,uint256)");

    function setUp() public override {
        super.setUp();
        (ord, id) = _openAndRegister(1, 600);
    }

    function _closed(bytes32 oid) internal view returns (bool c) {
        (,,,,,,,,, c) = dest.orders(oid);
    }

    // ----------------------------------------------------------- fillDeadline is inclusive

    function test_reserve_is_allowed_exactly_at_the_deadline_and_rejected_one_second_later() public noSilentFailures {
        vm.warp(ord.fillDeadline);
        _reserve(solverA, id, 10e6); // now == fillDeadline: still open
        vm.warp(ord.fillDeadline + 1);
        vm.prank(solverB);
        vm.expectRevert(DestinationSettler.PastDeadline.selector);
        dest.reserve(id, 10e6);
    }

    function test_close_at_exactly_the_deadline_is_a_noop_and_one_second_later_it_closes() public noSilentFailures {
        vm.warp(ord.fillDeadline);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, ord.fillDeadline);
        assertFalse(_closed(id), "still open at the deadline second");
        vm.warp(ord.fillDeadline + 1);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, ord.fillDeadline);
        assertTrue(_closed(id));
    }

    function test_early_blind_close_does_not_close_an_unregistered_order() public noSilentFailures {
        bytes32 ghost = keccak256("never-registered");
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), ghost, uint32(block.timestamp + 100)); // the supplied deadline is still in the future
        assertFalse(_closed(ghost), "an unregistered order must honour the deadline Lasna supplied");
    }

    // ------------------------------------------------------ reservation expiry is inclusive

    function test_a_reservation_is_live_at_its_expiry_second_and_slashed_one_second_later() public noSilentFailures {
        _reserve(solverA, id, 100e6); // bond 10e6, expires 30 s from now
        uint256 expiry = block.timestamp + dest.RESERVATION_WINDOW();
        uint256 before_ = uniToken.balanceOf(recipient);

        vm.warp(expiry);
        dest.sweep(id);
        assertEq(uniToken.balanceOf(recipient), before_, "not slashed at the expiry second");
        (,,,,, bool active) = dest.reservations(id, solverA);
        assertTrue(active);

        vm.warp(expiry + 1);
        dest.sweep(id);
        assertEq(uniToken.balanceOf(recipient) - before_, 10e6, "slashed one second later");
    }

    // ----------------------------------------------- closed order beats every other check

    function test_reserve_and_fill_after_close_report_OrderClosedAlready() public noSilentFailures {
        _reserve(solverA, id, 100e6);
        vm.warp(ord.fillDeadline + 1);
        vm.prank(UNI_PROXY);
        dest.close(address(reactive), id, ord.fillDeadline);
        assertTrue(_closed(id));

        vm.prank(solverB);
        vm.expectRevert(DestinationSettler.OrderClosedAlready.selector);
        dest.reserve(id, 10e6);
        vm.prank(solverA);
        vm.expectRevert(DestinationSettler.OrderClosedAlready.selector);
        dest.fill(id, 1e6, solverA);
    }

    // ------------------------------------------------- settled reservations are never re-slashed

    function test_a_solver_that_filled_in_full_is_not_slashed_again_at_a_later_sweep() public noSilentFailures {
        _reserve(solverA, id, 100e6);
        _fill(solverA, id, 100e6);
        vm.warp(block.timestamp + 31);
        vm.recordLogs();
        dest.sweep(id);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i; i < logs.length; ++i) assertTrue(logs[i].topics[0] != SLASHED, "no Slashed event for a settled reservation");
        assertEq(dest.solversOf(id).length, 0, "and its slot is freed");
    }
}
