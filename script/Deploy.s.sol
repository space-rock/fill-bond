// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

import {Script, console} from "forge-std/Script.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";
import {MockUSDC} from "../src/MockUSDC.sol";
import {OriginSettler} from "../src/OriginSettler.sol";
import {DestinationSettler} from "../src/DestinationSettler.sol";
import {FillBondReactive} from "../src/FillBondReactive.sol";
import {Constants} from "../src/lib/Constants.sol";

/// Deploy order (each step is its own --sig, run against the matching --rpc-url):
///   1. deployReactive()  -- Lasna            (reactive first: settlers need its address, it is immutable there)
///   2. deployBase()      -- Base Sepolia     (MockUSDC + OriginSettler)
///   3. deployUnichain()  -- Unichain Sepolia (MockUSDC + DestinationSettler)
///   4. initReactive()    -- Lasna            (one-shot subscriptions to the exact settler addresses)
contract Deploy is Script {
    /// @dev Output directory for deployment JSON. Defaults to "deployments"; set DEPLOY_DIR to keep a throwaway stack apart.
    function _dir() internal view returns (string memory) {
        return vm.envOr("DEPLOY_DIR", string("deployments"));
    }

    function LASNA_FILE() internal view returns (string memory) { return string.concat(_dir(), "/lasna.json"); }
    function BASE_FILE() internal view returns (string memory) { return string.concat(_dir(), "/base-sepolia.json"); }
    function UNI_FILE() internal view returns (string memory) { return string.concat(_dir(), "/unichain-sepolia.json"); }

    function deployReactive() external {
        uint256 fund = vm.envOr("REACTIVE_FUND_WEI", uint256(2 ether)); // lREACT
        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        FillBondReactive r = new FillBondReactive{value: fund}(Constants.BASE_SEPOLIA, Constants.UNICHAIN_SEPOLIA);
        vm.stopBroadcast();

        string memory k = "lasna";
        vm.serializeAddress(k, "reactive", address(r));
        string memory out = vm.serializeUint(k, "chainId", Constants.LASNA);
        vm.writeJson(out, LASNA_FILE());
        console.log("FillBondReactive", address(r));
    }

    function deployBase() external {
        address reactive = _read(LASNA_FILE(), ".reactive");
        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        MockUSDC usdc = new MockUSDC();
        OriginSettler o = new OriginSettler(IPayable(payable(Constants.BASE_PROXY)), reactive);
        vm.stopBroadcast();

        string memory k = "base";
        vm.serializeAddress(k, "usdc", address(usdc));
        vm.serializeAddress(k, "reactive", reactive);
        vm.serializeAddress(k, "originSettler", address(o));
        string memory out = vm.serializeUint(k, "chainId", Constants.BASE_SEPOLIA);
        vm.writeJson(out, BASE_FILE());
        console.log("MockUSDC (Base)", address(usdc));
        console.log("OriginSettler", address(o));
    }

    function deployUnichain() external {
        address reactive = _read(LASNA_FILE(), ".reactive");
        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        MockUSDC usdc = new MockUSDC();
        DestinationSettler d = new DestinationSettler(IPayable(payable(Constants.UNICHAIN_PROXY)), reactive);
        vm.stopBroadcast();

        string memory k = "uni";
        vm.serializeAddress(k, "usdc", address(usdc));
        vm.serializeAddress(k, "reactive", reactive);
        vm.serializeAddress(k, "destinationSettler", address(d));
        string memory out = vm.serializeUint(k, "chainId", Constants.UNICHAIN_SEPOLIA);
        vm.writeJson(out, UNI_FILE());
        console.log("MockUSDC (Unichain)", address(usdc));
        console.log("DestinationSettler", address(d));
    }

    function initReactive() external {
        address reactive = _read(LASNA_FILE(), ".reactive");
        address origin = _read(BASE_FILE(), ".originSettler");
        address dest = _read(UNI_FILE(), ".destinationSettler");
        vm.startBroadcast(vm.envUint("DEPLOYER_PK"));
        FillBondReactive(payable(reactive)).init(origin, dest);
        vm.stopBroadcast();
        console.log("init: subscribed to", origin, dest);
    }

    function _read(string memory file, string memory key) internal view returns (address) {
        return vm.parseJsonAddress(vm.readFile(file), key);
    }
}
