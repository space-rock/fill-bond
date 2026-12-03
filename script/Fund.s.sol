// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {Constants} from "../src/lib/Constants.sol";

/// Funding + debt checks.
///   fundBase()     --rpc-url base_sepolia      mint input USDC to the user, ETH for callback billing + gas
///   fundUnichain() --rpc-url unichain_sepolia  mint output USDC to solvers, ETH for callback billing + gas
///   fundLasna()    --rpc-url lasna             depositTo(reactive): reserves that pay for reactive txs
///   checkDebt()    (any chain)                 prints debt of the relevant contract on the connected chain
/// Callbacks are billed to the destination contract in that chain's native token. A contract in debt receives nothing.
contract Fund is Script {
    function fundBase() external {
        address usdc = _addr(string.concat(_dir(), "/base-sepolia.json"), ".usdc");
        address origin = _addr(string.concat(_dir(), "/base-sepolia.json"), ".originSettler");
        uint256 settlerEth = vm.envOr("SETTLER_ETH_WEI", uint256(0.02 ether));
        uint256 actorEth = vm.envOr("ACTOR_ETH_WEI", uint256(0.005 ether));

        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        MockUSDC(usdc).mint(_user(), 1_000_000e6);
        _send(origin, settlerEth);
        _send(_user(), actorEth);
        vm.stopBroadcast();
    }

    function fundUnichain() external {
        address usdc = _addr(string.concat(_dir(), "/unichain-sepolia.json"), ".usdc");
        address dest = _addr(string.concat(_dir(), "/unichain-sepolia.json"), ".destinationSettler");
        uint256 settlerEth = vm.envOr("SETTLER_ETH_WEI", uint256(0.02 ether));
        uint256 actorEth = vm.envOr("ACTOR_ETH_WEI", uint256(0.005 ether));

        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        _send(dest, settlerEth);
        for (uint256 i; i < 3; ++i) {
            MockUSDC(usdc).mint(_solver(i), 1_000_000e6);
            _send(_solver(i), actorEth);
        }
        vm.stopBroadcast();
    }

    function fundLasna() external {
        address reactive = _addr(string.concat(_dir(), "/lasna.json"), ".reactive");
        uint256 amount = vm.envOr("DEPOSIT_WEI", uint256(1 ether));
        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        (bool ok,) = Constants.SYSTEM.call{value: amount}(abi.encodeWithSignature("depositTo(address)", reactive));
        require(ok, "depositTo failed");
        vm.stopBroadcast();
    }

    function checkDebt() external view {
        if (block.chainid == Constants.BASE_SEPOLIA) {
            address o = _addr(string.concat(_dir(), "/base-sepolia.json"), ".originSettler");
            console.log("Base: OriginSettler debt", IPayable(payable(Constants.BASE_PROXY)).debt(o), "balance", o.balance);
        } else if (block.chainid == Constants.UNICHAIN_SEPOLIA) {
            address d = _addr(string.concat(_dir(), "/unichain-sepolia.json"), ".destinationSettler");
            console.log(
                "Unichain: DestinationSettler debt", IPayable(payable(Constants.UNICHAIN_PROXY)).debt(d), "balance", d.balance
            );
        } else if (block.chainid == Constants.LASNA) {
            address r = _addr(string.concat(_dir(), "/lasna.json"), ".reactive");
            console.log("Lasna: FillBondReactive debt", IPayable(payable(Constants.SYSTEM)).debt(r), "balance", r.balance);
        } else {
            revert("unknown chain");
        }
    }

    function _send(address to, uint256 amount) internal {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount}("");
        require(ok, "eth send failed");
    }

    function _user() internal view returns (address) {
        return vm.addr(vm.envUint("USER_PK"));
    }

    function _solver(uint256 i) internal view returns (address) {
        string[3] memory keys = ["SOLVER_A_PK", "SOLVER_B_PK", "SOLVER_C_PK"];
        return vm.addr(vm.envUint(keys[i]));
    }

    /// @dev Output directory for deployment JSON. Defaults to "deployments"; set DEPLOY_DIR to keep a throwaway stack apart.
    function _dir() internal view returns (string memory) {
        return vm.envOr("DEPLOY_DIR", string("deployments"));
    }

    function _addr(string memory file, string memory key) internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile(file), key);
    }
}
