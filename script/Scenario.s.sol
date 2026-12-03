// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {OriginSettler} from "../src/OriginSettler.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";
import {Order} from "../src/lib/Types.sol";

/// Manual step-by-step version of the 3-solver demo (bench/scenario.ts automates the waiting between steps).
///   openOrder()              --rpc-url base_sepolia       user escrows 1010, wants 1000; prints orderId
///   reserveAndFill(orderId)  --rpc-url unichain_sepolia   A:400  B:350  C:250 reserve (each posts a 10% bond);
///                                                          A and B fill straight away; C walks away
/// then wait for the deadline: the cron closes the order, C is slashed, the user is refunded.
/// Reserving and filling must happen in ONE run: a reservation only lasts 30 s, and a separate script invocation
/// (compile + simulate) can easily take longer than that, in which case the contract correctly rejects the fill.
contract Scenario is Script {
    function openOrder() external {
        address origin = _addr(string.concat(_dir(), "/base-sepolia.json"), ".originSettler");
        address inTok = _addr(string.concat(_dir(), "/base-sepolia.json"), ".usdc");
        address outTok = _addr(string.concat(_dir(), "/unichain-sepolia.json"), ".usdc");
        uint256 window = vm.envOr("FILL_WINDOW_SECS", uint256(180));
        uint256 pk = vm.envUint("USER_PK");

        Order memory o = Order({
            user: vm.addr(pk),
            inputToken: inTok,
            inputAmount: 1010e6,
            outputToken: outTok,
            outputAmount: 1000e6,
            recipient: vm.addr(pk),
            fillDeadline: uint32(block.timestamp + window),
            nonce: block.timestamp
        });
        vm.startBroadcast(pk);
        IERC20(inTok).approve(origin, o.inputAmount);
        bytes32 id = OriginSettler(payable(origin)).open(o);
        vm.stopBroadcast();
        console.log("orderId");
        console.logBytes32(id);
    }

    function reserveAndFill(bytes32 id) external {
        DestinationSettler d =
            DestinationSettler(payable(_addr(string.concat(_dir(), "/unichain-sepolia.json"), ".destinationSettler")));
        address tok = _addr(string.concat(_dir(), "/unichain-sepolia.json"), ".usdc");
        uint256[3] memory amts = [uint256(400e6), 350e6, 250e6];
        string[3] memory keys = ["SOLVER_A_PK", "SOLVER_B_PK", "SOLVER_C_PK"];
        for (uint256 i; i < 3; ++i) {
            uint256 pk = vm.envUint(keys[i]);
            vm.startBroadcast(pk);
            IERC20(tok).approve(address(d), type(uint256).max);
            d.reserve(id, amts[i]);
            if (i < 2) d.fill(id, amts[i], vm.addr(pk)); // A and B repay themselves on Base; C (i == 2) walks away
            vm.stopBroadcast();
        }
    }

    /// @dev Output directory for deployment JSON. Defaults to "deployments"; set DEPLOY_DIR to keep a throwaway stack apart.
    function _dir() internal view returns (string memory) {
        return vm.envOr("DEPLOY_DIR", string("deployments"));
    }

    function _addr(string memory file, string memory key) internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile(file), key);
    }
}
