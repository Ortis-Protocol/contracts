// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {NetizenVerifyingPaymaster} from "../src/NetizenVerifyingPaymaster.sol";

/// @notice Tops up an already-deployed paymaster's EntryPoint gas deposit.
///         `deposit()` is deliberately open (anyone may fund the community's
///         gas), so this needs no ownership — any funded key can run it.
///
///         Env: PAYMASTER (address), DEPOSIT_WEI (amount).
contract TopUpPaymaster is Script {
    function run() external {
        NetizenVerifyingPaymaster paymaster = NetizenVerifyingPaymaster(payable(vm.envAddress("PAYMASTER")));
        uint256 depositWei = vm.envUint("DEPOSIT_WEI");

        vm.startBroadcast();
        paymaster.deposit{value: depositWei}();
        vm.stopBroadcast();

        console.log("deposited (wei):", depositWei);
        console.log("new deposit:", paymaster.getDeposit());
    }
}
