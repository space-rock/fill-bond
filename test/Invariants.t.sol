// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.29;

import {Harness} from "./Harness.sol";
import {Order} from "../src/lib/Types.sol";

/// @notice The test contract is its own fuzz handler: every `act_*` is a bounded, non-reverting action.
contract InvariantsTest is Harness {
    bytes32[] internal ids;
    uint256 internal nonce;
    bool internal reactiveReverted;
    uint256 internal constant N_SOLVERS = 10;
    address[] internal solvers;
    // What a *correct* ledger must show, tracked independently of the contracts under test.
    mapping(bytes32 => uint256) internal ghostRefunded; // the first refund only
    mapping(bytes32 => bool) internal ghostRefundDone;
    address internal rogueSink = makeAddr("rogueSink"); // receives every rogue release, so double payment is visible
    uint256 internal ghostSinkTotal;

    function setUp() public override {
        super.setUp();
        solvers.push(solverA);
        solvers.push(solverB);
        solvers.push(solverC);
        for (uint256 i = 3; i < N_SOLVERS; ++i) {
            address s = address(uint160(0xA000 + i));
            uniToken.mint(s, 1_000_000e6);
            vm.prank(s);
            uniToken.approve(address(dest), type(uint256).max);
            solvers.push(s);
        }
        targetContract(address(this));
        bytes4[] memory sel = new bytes4[](18);
        sel[0] = this.act_open.selector;
        sel[1] = this.act_reserve.selector;
        sel[2] = this.act_fill.selector;
        sel[3] = this.act_warp.selector;
        sel[4] = this.act_cron.selector;
        sel[5] = this.act_deliverLog.selector;
        sel[6] = this.act_deliverCb.selector;
        sel[7] = this.act_redeliverLog.selector;
        sel[8] = this.act_dropCb.selector;
        sel[9] = this.act_dropLog.selector;
        sel[10] = this.act_sweep.selector;
        sel[11] = this.act_closeDirect.selector;
        sel[12] = this.act_reannounce.selector;
        sel[13] = this.act_rogueRelease.selector;
        sel[14] = this.act_rogueRefund.selector;
        sel[15] = this.act_fillAll.selector;
        sel[16] = this.act_fillOver.selector;
        sel[17] = this.act_crowd.selector;
        targetSelector(FuzzSelector({addr: address(this), selectors: sel}));
    }

    // ------------------------------------------------------------------ actions

    function act_open(uint256 inAmt, uint256 outAmt, uint256 window) external {
        if (ids.length >= 6) return;
        Order memory o = Order({
            user: user,
            inputToken: address(baseToken),
            inputAmount: bound(inAmt, 1e6, 5000e6),
            outputToken: address(uniToken),
            outputAmount: bound(outAmt, 1e6, 5000e6),
            recipient: recipient,
            fillDeadline: uint32(block.timestamp + bound(window, 61, 3600)),
            nonce: nonce++
        });
        vm.prank(user);
        try origin.open(o) returns (bytes32 id) {
            ids.push(id);
        } catch {}
        _sync();
    }

    function act_reserve(uint256 oSeed, uint256 sSeed, uint256 amt) external {
        if (ids.length == 0) return;
        vm.prank(solvers[sSeed % N_SOLVERS]);
        try dest.reserve(ids[oSeed % ids.length], bound(amt, 1e6, 2000e6)) {} catch {}
        _sync();
    }

    function act_fill(uint256 oSeed, uint256 sSeed, uint256 amt) external {
        if (ids.length == 0) return;
        address s = solvers[sSeed % N_SOLVERS];
        vm.prank(s);
        try dest.fill(ids[oSeed % ids.length], bound(amt, 1e6, 600e6), s) {} catch {}
        _sync();
    }

    /// @dev Models a faulty reactive contract: release with arbitrary amounts and *reused* keys. Base must stay correct on
    ///      its own, so a key pays once and the books can never exceed the deposit.
    function act_rogueRelease(uint256 oSeed, uint256 keySeed, uint256 amt) external {
        if (ids.length == 0) return;
        bytes32 id = ids[oSeed % ids.length];
        bytes32 key = keccak256(abi.encode("rogue", keySeed % 5)); // few keys, so they are reused
        uint256 amount = bound(amt, 0, origin.deposited(id) * 2);
        bool fresh = !origin.paid(key);
        vm.prank(BASE_PROXY);
        try origin.release(address(reactive), id, key, rogueSink, amount) {
            if (fresh) ghostSinkTotal += amount;
        } catch {}
        _sync();
    }

    function act_rogueRefund(uint256 oSeed, uint256 amt) external {
        if (ids.length == 0) return;
        bytes32 id = ids[oSeed % ids.length];
        uint256 amount = bound(amt, 0, origin.deposited(id) * 2);
        // the first refund wins, whoever made it (the honest reactive path or an earlier rogue call)
        if (origin.closedOut(id) && !ghostRefundDone[id]) {
            ghostRefunded[id] = origin.refunded(id);
            ghostRefundDone[id] = true;
        }
        bool first = !origin.closedOut(id);
        vm.prank(BASE_PROXY);
        try origin.refund(address(reactive), id, amount) {
            if (first) {
                ghostRefunded[id] = amount;
                ghostRefundDone[id] = true;
            }
        } catch {}
        _sync();
    }

    /// @dev Fill a reservation exactly in full: random amounts almost never land on the exact remainder.
    function act_fillAll(uint256 oSeed, uint256 sSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[oSeed % ids.length];
        address s = solvers[sSeed % N_SOLVERS];
        (uint256 amount, uint256 filled,,,, bool active) = dest.reservations(id, s);
        if (!active) return;
        vm.prank(s);
        try dest.fill(id, amount - filled, s) {} catch {}
        _sync();
    }

    /// @dev Try to fill one unit more than reserved: must always be refused.
    function act_fillOver(uint256 oSeed, uint256 sSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[oSeed % ids.length];
        address s = solvers[sSeed % N_SOLVERS];
        (uint256 amount, uint256 filled,,,, bool active) = dest.reservations(id, s);
        if (!active) return;
        vm.prank(s);
        try dest.fill(id, amount - filled + 1, s) {} catch {}
        _sync();
    }

    /// @dev Every solver tries to reserve the minimum at once, to push past the concurrent-solver cap.
    function act_crowd(uint256 oSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[oSeed % ids.length];
        (,, uint256 out,,,,,,,) = dest.orders(id);
        uint256 min = out / 100;
        if (min == 0) return;
        for (uint256 i; i < N_SOLVERS; ++i) {
            vm.prank(solvers[i]);
            try dest.reserve(id, min) {} catch {}
        }
        _sync();
    }

    function act_sweep(uint256 oSeed) external {
        if (ids.length == 0) return;
        try dest.sweep(ids[oSeed % ids.length]) {} catch {}
        _sync();
    }

    /// @dev Unichain closes an order directly (as a callback would), early or late.
    function act_closeDirect(uint256 oSeed) external {
        if (ids.length == 0) return;
        bytes32 id = ids[oSeed % ids.length];
        (,,, uint32 dl,,,,,,) = dest.orders(id);
        vm.prank(UNI_PROXY);
        try dest.close(address(reactive), id, dl) {} catch {}
        _sync();
    }

    function act_reannounce(uint256 oSeed) external {
        if (ids.length == 0) return;
        vm.prank(user);
        try origin.reannounce(ids[oSeed % ids.length]) {} catch {}
        _sync();
    }

    function act_warp(uint256 secs) external {
        vm.warp(block.timestamp + bound(secs, 1, 400));
        vm.roll(block.number + 1);
    }

    function act_cron() external {
        _queueCron();
    }

    function act_deliverLog(uint256 seed) external {
        (bool found, uint256 i) = _nthUndoneLog(seed);
        if (!found) return;
        _safeDeliverLog(i);
    }

    function act_deliverCb(uint256 seed) external {
        (bool found, uint256 j) = _nthUndoneCb(seed);
        if (!found) return;
        deliverCallback(j);
    }

    function act_redeliverLog(uint256 seed) external {
        if (inbox.length == 0) return;
        vm.prank(SYS);
        try reactive.react(inbox[seed % inbox.length]) {} catch {
            reactiveReverted = true;
        }
        _sync();
    }

    /// @dev A log that never reaches Lasna (it was out of funds).
    function act_dropLog(uint256 seed) external {
        (bool found, uint256 i) = _nthUndoneLog(seed);
        if (found) inboxDone[i] = true;
    }

    function act_dropCb(uint256 seed) external {
        (bool found, uint256 j) = _nthUndoneCb(seed);
        if (found) cbq[j].done = true;
    }

    // --------------------------------------------------------------- invariants

    /// Base keeps its own books whatever Lasna says.
    function invariant_origin_released_plus_refunded_le_deposited() public view {
        for (uint256 i; i < ids.length; ++i) {
            assertLe(origin.released(ids[i]) + origin.refunded(ids[i]), origin.deposited(ids[i]));
        }
    }

    /// Unichain is the authority: never overfilled, never overbooked.
    function invariant_dest_fills_bounded_by_output() public view {
        for (uint256 i; i < ids.length; ++i) {
            (,, uint256 outAmt,, uint256 reserved, uint256 filled,,,,) = dest.orders(ids[i]);
            assertLe(filled, outAmt);
            assertLe(reserved, outAmt);
            assertLe(filled, reserved);
        }
    }

    /// Token balances are exactly solvent on both chains.
    function invariant_origin_balance_equals_unreleased_escrow() public view {
        uint256 owed;
        for (uint256 i; i < ids.length; ++i) {
            owed += origin.deposited(ids[i]) - origin.released(ids[i]) - origin.refunded(ids[i]);
        }
        assertEq(baseToken.balanceOf(address(origin)), owed);
    }

    function invariant_dest_balance_equals_outstanding_bonds() public view {
        uint256 bonds;
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 s; s < N_SOLVERS; ++s) {
                (,,, uint256 bondLeft,,) = dest.reservations(ids[i], solvers[s]);
                bonds += bondLeft;
            }
        }
        assertEq(uniToken.balanceOf(address(dest)), bonds);
    }

    /// A reservation that is no longer active (filled in full, or swept) must hold no bond: it was returned or slashed.
    function invariant_settled_reservations_hold_no_bond() public view {
        for (uint256 i; i < ids.length; ++i) {
            for (uint256 s; s < N_SOLVERS; ++s) {
                (,,, uint256 bondLeft,, bool active) = dest.reservations(ids[i], solvers[s]);
                if (!active) assertEq(bondLeft, 0, "bond stranded on a settled reservation");
            }
        }
    }

    /// The recipient is paid by the fills and by slashes, and by nothing else.
    function invariant_recipient_receives_exactly_fills_plus_slashes() public view {
        uint256 expected;
        for (uint256 i; i < ids.length; ++i) {
            (,,,,, uint256 filled,, uint256 slashed,,) = dest.orders(ids[i]);
            expected += filled + slashed;
        }
        assertEq(uniToken.balanceOf(recipient), expected);
    }

    /// Base tokens only ever move between the escrow, the user and the solvers: none leak to the proxy or anywhere else.
    function invariant_base_tokens_are_conserved() public view {
        uint256 held = baseToken.balanceOf(user) + baseToken.balanceOf(address(origin));
        for (uint256 s; s < N_SOLVERS; ++s) held += baseToken.balanceOf(solvers[s]);
        held += baseToken.balanceOf(rogueSink);
        assertEq(held, baseToken.totalSupply());
    }

    /// The cap counts live reservations only, and is never exceeded.
    function invariant_solver_cap_respected() public view {
        for (uint256 i; i < ids.length; ++i) {
            assertLe(dest.solversOf(ids[i]).length, dest.MAX_SOLVERS());
        }
    }

    /// Base's books match an independent ledger even against a faulty reactive contract: the first refund is final, and
    /// every reused fillKey pays only once (the sink holds exactly one payment per distinct key).
    function invariant_origin_books_match_an_independent_ledger() public view {
        for (uint256 i; i < ids.length; ++i) {
            if (ghostRefundDone[ids[i]]) assertEq(origin.refunded(ids[i]), ghostRefunded[ids[i]], "refund changed after the first");
        }
        assertEq(baseToken.balanceOf(rogueSink), ghostSinkTotal, "a fillKey paid more than once");
    }

    function invariant_react_never_reverts() public view {
        assertFalse(reactiveReverted);
    }

    // ------------------------------------------------------------------ helpers

    function _sync() internal {
        _collectLogs();
        _pullCallbacks();
    }

    function _safeDeliverLog(uint256 i) internal {
        inboxDone[i] = true;
        vm.prank(SYS);
        try reactive.react(inbox[i]) {} catch {
            reactiveReverted = true;
        }
        _sync();
    }

    function _nthUndoneLog(uint256 seed) internal view returns (bool, uint256) {
        uint256 n;
        for (uint256 i; i < inbox.length; ++i) {
            if (!inboxDone[i]) n++;
        }
        if (n == 0) return (false, 0);
        uint256 target = seed % n;
        for (uint256 i; i < inbox.length; ++i) {
            if (inboxDone[i]) continue;
            if (target == 0) return (true, i);
            target--;
        }
        return (false, 0);
    }

    function _nthUndoneCb(uint256 seed) internal view returns (bool, uint256) {
        uint256 n;
        for (uint256 j; j < cbq.length; ++j) {
            if (!cbq[j].done) n++;
        }
        if (n == 0) return (false, 0);
        uint256 target = seed % n;
        for (uint256 j; j < cbq.length; ++j) {
            if (cbq[j].done) continue;
            if (target == 0) return (true, j);
            target--;
        }
        return (false, 0);
    }
}
