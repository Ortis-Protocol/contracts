// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Script, console} from "forge-std/Script.sol";
import {IEntryPoint} from "@account-abstraction/contracts/interfaces/IEntryPoint.sol";
import {NetizenVerifyingPaymaster} from "../src/NetizenVerifyingPaymaster.sol";

/// @notice Deploys `NetizenVerifyingPaymaster`, stakes it with the
///         EntryPoint (a HARD precondition — the voucher nonce is burned
///         during validation, which ERC-7562 only permits for a staked
///         entity), funds its gas deposit, and hands ownership to a
///         Safe/Timelock. One run per chain.
///
///         The owner is a FULL CUSTODIAN of the deposit (`deposit()` is
///         open; `withdrawTo`/`withdrawStake` are onlyOwner) — it must be
///         the community's Safe or Timelock, never a deployer EOA. This
///         script refuses to leave the broadcaster as owner.
///
///         Env (all required):
///           ENTRYPOINT        — EntryPoint v0.7 (0x0000000071727De22E5E9d8BAf0edAc6f37da032)
///           SPONSOR_SIGNER    — the UNFUNDED address whose key signs vouchers
///                               ($SIGNER_SPONSOR_KEY's address; the paymaster's
///                               deposit pays gas, this key never holds funds)
///           PAYMASTER_OWNER   — Safe/Timelock that will own the paymaster
///           STAKE_WEI         — stake amount (e.g. 1 ether on Gnosis)
///           UNSTAKE_DELAY_SEC — e.g. 86400 (1 day)
///           DEPOSIT_WEI       — initial gas deposit (e.g. 5 ether)
///
///         Run:
///           forge script script/DeployPaymaster.s.sol \
///             --rpc-url "$RPC_URL" --broadcast --private-key "$DEPLOYER_KEY"
///
///         Afterwards: put the printed address into the node manifest's
///         `identity.authBridge.paymaster["<chainId>"]` and re-render.
contract DeployPaymaster is Script {
    function run() external {
        IEntryPoint entryPoint = IEntryPoint(vm.envAddress("ENTRYPOINT"));
        address sponsorSigner = vm.envAddress("SPONSOR_SIGNER");
        address paymasterOwner = vm.envAddress("PAYMASTER_OWNER");
        uint256 stakeWei = vm.envUint("STAKE_WEI");
        uint32 unstakeDelaySec = uint32(vm.envUint("UNSTAKE_DELAY_SEC"));
        uint256 depositWei = vm.envUint("DEPOSIT_WEI");

        vm.startBroadcast();
        address deployer = msg.sender;
        require(paymasterOwner != deployer, "PAYMASTER_OWNER must not be the deployer EOA (owner = full custodian)");

        NetizenVerifyingPaymaster paymaster = new NetizenVerifyingPaymaster(entryPoint, sponsorSigner);
        paymaster.addStake{value: stakeWei}(unstakeDelaySec);
        paymaster.deposit{value: depositWei}();
        paymaster.transferOwnership(paymasterOwner);
        vm.stopBroadcast();

        console.log("NetizenVerifyingPaymaster:", address(paymaster));
        console.log("  chain id:", block.chainid);
        console.log("  sponsorSigner:", sponsorSigner);
        console.log("  owner:", paymasterOwner);
        console.log("  staked (wei):", stakeWei);
        console.log("  deposited (wei):", depositWei);
    }
}
