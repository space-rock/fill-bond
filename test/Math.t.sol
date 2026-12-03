// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Test} from "forge-std/Test.sol";
import {OrderLib} from "../src/lib/Types.sol";

/// @notice The arithmetic every chain must agree on, fuzzed in isolation.
contract MathTest is Test {
    /// For any split of the output amount, the floored payouts never add up to more than the escrowed input.
    function testFuzz_payouts_never_exceed_the_input(uint256 inAmt, uint256 outAmt, uint256 a, uint256 b, uint256 c)
        public
        pure
    {
        inAmt = bound(inAmt, 1, 1e30);
        outAmt = bound(outAmt, 1, 1e30);
        a = bound(a, 0, outAmt);
        b = bound(b, 0, outAmt - a);
        c = bound(c, 0, outAmt - a - b);
        uint256 paid = OrderLib.payout(a, inAmt, outAmt) + OrderLib.payout(b, inAmt, outAmt) + OrderLib.payout(c, inAmt, outAmt);
        assertLe(paid, inAmt);
        assertLe(paid, ((a + b + c) * inAmt) / outAmt, "never more than the exact pro-rata amount");
    }

    function testFuzz_a_full_fill_pays_exactly_the_input(uint256 inAmt, uint256 outAmt) public pure {
        inAmt = bound(inAmt, 1, 1e30);
        outAmt = bound(outAmt, 1, 1e30);
        assertEq(OrderLib.payout(outAmt, inAmt, outAmt), inAmt);
    }

    /// The bond-return clamp in DestinationSettler.fill can never be needed: however a reservation is filled in parts,
    /// each pro-rata bond return is at most what is left.
    function testFuzz_bond_returns_never_exceed_the_remaining_bond(uint256 amount, uint256 f1, uint256 f2, uint256 f3) public pure {
        amount = bound(amount, 10, 1e30);
        uint256 bond = (amount * 1000) / 10_000;
        f1 = bound(f1, 1, amount);
        f2 = bound(f2, 1, amount);
        f3 = bound(f3, 1, amount);
        uint256 filled;
        uint256 left = bond;
        uint256[3] memory parts = [f1, f2, f3];
        for (uint256 i; i < 3; ++i) {
            uint256 part = parts[i];
            if (filled + part > amount) part = amount - filled;
            if (part == 0) break;
            filled += part;
            uint256 back = filled == amount ? left : (bond * part) / amount;
            assertLe(back, left, "pro-rata return fits in what is left");
            left -= back;
        }
    }

    /// With order amounts capped at uint128 and any single fill capped at uint96, the payout can never overflow.
    function testFuzz_F1_payout_cannot_overflow_under_the_amount_caps(uint128 inAmt, uint128 outAmt, uint96 fill) public pure {
        vm.assume(outAmt > 0 && inAmt > 0);
        uint256 f = bound(fill, 0, uint256(outAmt) < type(uint96).max ? outAmt : type(uint96).max);
        uint256 paid = OrderLib.payout(f, inAmt, outAmt); // must not revert
        assertLe(paid, ((f * uint256(inAmt)) / uint256(outAmt)));
    }
}

