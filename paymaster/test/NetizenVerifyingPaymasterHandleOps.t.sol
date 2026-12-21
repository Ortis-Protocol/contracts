// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {EntryPoint} from "@account-abstraction/contracts/core/EntryPoint.sol";
import {IEntryPoint} from "@account-abstraction/contracts/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "@account-abstraction/contracts/interfaces/PackedUserOperation.sol";
import {SimpleAccount} from "@account-abstraction/contracts/samples/SimpleAccount.sol";
import {SimpleAccountFactory} from "@account-abstraction/contracts/samples/SimpleAccountFactory.sol";
import {MessageHashUtils} from "@openzeppelin/contracts/utils/cryptography/MessageHashUtils.sol";
import {NetizenVerifyingPaymaster} from "../src/NetizenVerifyingPaymaster.sol";

/// @dev I-1: exposes EntryPoint's own (internal, pure) required-prefund
///      arithmetic without changing anything about how EntryPoint behaves —
///      inheriting it and adding one more external view is the only way to
///      reach `_getRequiredPrefund` from a test, since it is `internal`.
///      Used for I-2 below: pinning that the TypeScript `requiredPrefund`
///      formula (`packages/signer/src/vouchers.ts`) matches EntryPoint's own
///      formula for the exact op this test submits, not just "by reading."
contract EntryPointHarness is EntryPoint {
    function requiredPrefundOf(PackedUserOperation calldata userOp) external pure returns (uint256) {
        MemoryUserOp memory mUserOp;
        _copyUserOpToMemory(userOp, mUserOp);
        return _getRequiredPrefund(mUserOp);
    }
}

/// @dev I-1 + I-2 (whole-plan final review). Every test in
///      `NetizenVerifyingPaymaster.t.sol` `vm.prank`s as the EntryPoint and
///      calls `validatePaymasterUserOp` directly — deliberately, to isolate
///      paymaster logic (see that file's header). That isolation is exactly
///      why the review's C-1 (the signer only ever sponsors an EOA `sender`,
///      which can never be a valid ERC-4337 account) went uncaught: nothing
///      ran a real `EntryPoint.handleOps`, so nothing ever needed a real
///      smart-account `sender`. This file closes that gap: it deploys a real
///      EntryPoint (via the harness above), a real `SimpleAccount` sender,
///      stakes and funds the paymaster, and drives the whole thing through
///      `handleOps` — the same call path a live bundler uses.
///
///      C-1 ITSELF IS NOT FIXED HERE. This test's `sender` is a real
///      `SimpleAccount` deployed directly by its factory (owner-controlled,
///      not derived from any subject), not an address the signer resolved
///      for a member. Deriving/resolving a member's real smart-account
///      address is the separate ZeroDev Kernel v3 tranche; this test only
///      proves the paymaster + EntryPoint side of the pipe works when a
///      real smart account IS the sender.
contract NetizenVerifyingPaymasterHandleOpsTest is Test {
    EntryPointHarness internal entryPoint;
    NetizenVerifyingPaymaster internal paymaster;
    SimpleAccountFactory internal factory;
    SimpleAccount internal account;

    uint256 internal constant SPONSOR_KEY = 0xA11CE;
    address internal sponsorSigner;

    uint256 internal constant OWNER_KEY = 0xACC0;
    address internal owner;

    address payable internal constant BENEFICIARY = payable(address(0xB3E5));

    // Generous but not extravagant gas limits for a trivial no-op self-call.
    // Reused for both the userOp itself and the I-2 expected-prefund
    // calculation below, so the two can never drift apart by copy-paste.
    uint128 internal constant VERIFICATION_GAS_LIMIT = 300_000;
    uint128 internal constant CALL_GAS_LIMIT = 100_000;
    uint256 internal constant PRE_VERIFICATION_GAS = 50_000;
    uint128 internal constant PM_VERIFICATION_GAS = 150_000;
    uint128 internal constant PM_POSTOP_GAS = 60_000;
    uint256 internal constant MAX_FEE_PER_GAS = 2 gwei;
    uint256 internal constant MAX_PRIORITY_FEE_PER_GAS = 1 gwei;

    function setUp() public {
        entryPoint = new EntryPointHarness();
        sponsorSigner = vm.addr(SPONSOR_KEY);
        owner = vm.addr(OWNER_KEY);

        paymaster = new NetizenVerifyingPaymaster(IEntryPoint(address(entryPoint)), sponsorSigner);

        // DEPLOYMENT PRECONDITION (see the contract's own doc comment): an
        // unstaked paymaster gets every userOp dropped under ERC-7562, and
        // an undeposited one fails EntryPoint's own "AA31 paymaster deposit
        // too low" check before validation even runs. Both are exercised for
        // real here, unlike the prank-based suite.
        vm.deal(address(this), 10 ether);
        paymaster.addStake{value: 1 ether}(1 days);
        paymaster.deposit{value: 5 ether}();

        factory = new SimpleAccountFactory(IEntryPoint(address(entryPoint)));
        account = factory.createAccount(owner, 0);
    }

    function _packUint128Pair(uint256 hi, uint256 lo) internal pure returns (bytes32) {
        return bytes32((hi << 128) | lo);
    }

    function _sign(uint256 privateKey, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @notice Runs a sponsored userOp through a REAL `EntryPoint.handleOps`
    ///         (not a prank), asserts it actually executes, and asserts the
    ///         paymaster's EntryPoint deposit decreases as a result. In the
    ///         same test, pins I-2: the TS `requiredPrefund` formula's five
    ///         gas fields, summed and multiplied by `maxFeePerGas` exactly as
    ///         `vouchers.ts` does it, must equal EntryPoint's own
    ///         `_getRequiredPrefund` for this op — so a future divergence
    ///         between the two formulas fails this test loudly instead of
    ///         silently rejecting every real sponsorship on-chain.
    function test_realHandleOpsExecutesASponsoredUserOpAndDecreasesPaymasterDeposit() public {
        // A trivial self-call (zero value, empty calldata) so the account's
        // own `execute()` path has something real to do without depending on
        // any other contract's behaviour.
        bytes memory callData = abi.encodeCall(SimpleAccount.execute, (address(account), 0, ""));

        PackedUserOperation memory userOp = PackedUserOperation({
            sender: address(account),
            nonce: entryPoint.getNonce(address(account), 0),
            initCode: "",
            callData: callData,
            accountGasLimits: _packUint128Pair(VERIFICATION_GAS_LIMIT, CALL_GAS_LIMIT),
            preVerificationGas: PRE_VERIFICATION_GAS,
            gasFees: _packUint128Pair(MAX_PRIORITY_FEE_PER_GAS, MAX_FEE_PER_GAS),
            paymasterAndData: "",
            signature: ""
        });

        // Placeholder header first (no tail) so hashStableFields below reads
        // the real paymasterVerificationGasLimit/paymasterPostOpGasLimit
        // fields, same two-step pattern NetizenVerifyingPaymaster.t.sol uses.
        userOp.paymasterAndData = abi.encodePacked(address(paymaster), PM_VERIFICATION_GAS, PM_POSTOP_GAS);

        // ---- I-2: TS requiredPrefund's five-field formula vs. EntryPoint's
        // own _getRequiredPrefund, for this exact op. ----
        uint256 expectedPrefundFromFiveFields = (
            uint256(VERIFICATION_GAS_LIMIT) + uint256(CALL_GAS_LIMIT) + uint256(PM_VERIFICATION_GAS)
                + uint256(PM_POSTOP_GAS) + PRE_VERIFICATION_GAS
        ) * MAX_FEE_PER_GAS;

        uint256 entryPointPrefund = entryPoint.requiredPrefundOf(userOp);
        assertEq(
            entryPointPrefund,
            expectedPrefundFromFiveFields,
            "TS requiredPrefund's five-field formula must equal EntryPoint's own _getRequiredPrefund for this op"
        );

        // ---- Build and sign the voucher, exactly as api.ts does: no
        // headroom, maxCostWei == requiredPrefund. ----
        bytes32 stableHash = paymaster.hashStableFields(userOp);
        bytes32 subjectHash = keccak256("subject-handleops");
        bytes32 voucherNonce = keccak256("voucher-handleops");
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        uint256 maxCostWei = entryPointPrefund;

        bytes32 voucherDigest =
            paymaster.hashSponsorshipVoucher(stableHash, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce);
        bytes memory voucherSignature = _sign(SPONSOR_KEY, voucherDigest);

        bytes memory paymasterData =
            abi.encode(validAfter, validUntil, voucherNonce, subjectHash, maxCostWei, voucherSignature);
        userOp.paymasterAndData = abi.encodePacked(address(paymaster), PM_VERIFICATION_GAS, PM_POSTOP_GAS, paymasterData);

        // ---- The account's own signature, over EntryPoint's real
        // userOpHash (which now covers the finished paymasterAndData). ----
        bytes32 userOpHash = entryPoint.getUserOpHash(userOp);
        bytes32 ethSignedHash = MessageHashUtils.toEthSignedMessageHash(userOpHash);
        userOp.signature = _sign(OWNER_KEY, ethSignedHash);

        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = userOp;

        uint256 depositBefore = entryPoint.balanceOf(address(paymaster));
        assertFalse(paymaster.usedVoucherNonces(address(account), voucherNonce), "sanity: nonce unused before handleOps");

        // The real call path: no vm.prank, no direct
        // validatePaymasterUserOp call. This exercises EntryPoint's deposit
        // accounting, stake requirement, and postOp settlement end to end.
        entryPoint.handleOps(ops, BENEFICIARY);

        uint256 depositAfter = entryPoint.balanceOf(address(paymaster));
        assertLt(
            depositAfter,
            depositBefore,
            "the paymaster's EntryPoint deposit must decrease after a real handleOps sponsorship"
        );
        assertTrue(
            paymaster.usedVoucherNonces(address(account), voucherNonce),
            "the voucher nonce must be consumed by the real handleOps path, not just by a direct validate call"
        );
    }

    /// @notice A userOp using the same paymaster but signed by a key that is
    ///         NOT the paymaster's sponsorSigner must fail real handleOps
    ///         validation ("AA33 reverted" family / paymaster-side
    ///         sig-failed rejection), not silently execute. Confirms the
    ///         paymaster's rejection path is real under handleOps too, not
    ///         only under the prank-based unit tests.
    function test_realHandleOpsRejectsAVoucherSignedByTheWrongKey() public {
        uint256 wrongKey = 0xB0B;

        bytes memory callData = abi.encodeCall(SimpleAccount.execute, (address(account), 0, ""));
        PackedUserOperation memory userOp = PackedUserOperation({
            sender: address(account),
            nonce: entryPoint.getNonce(address(account), 0),
            initCode: "",
            callData: callData,
            accountGasLimits: _packUint128Pair(VERIFICATION_GAS_LIMIT, CALL_GAS_LIMIT),
            preVerificationGas: PRE_VERIFICATION_GAS,
            gasFees: _packUint128Pair(MAX_PRIORITY_FEE_PER_GAS, MAX_FEE_PER_GAS),
            paymasterAndData: abi.encodePacked(address(paymaster), PM_VERIFICATION_GAS, PM_POSTOP_GAS),
            signature: ""
        });

        bytes32 stableHash = paymaster.hashStableFields(userOp);
        bytes32 subjectHash = keccak256("subject-wrongkey");
        bytes32 voucherNonce = keccak256("voucher-wrongkey");
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        uint256 maxCostWei = entryPoint.requiredPrefundOf(userOp);

        bytes32 voucherDigest =
            paymaster.hashSponsorshipVoucher(stableHash, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce);
        bytes memory badSignature = _sign(wrongKey, voucherDigest);

        bytes memory paymasterData =
            abi.encode(validAfter, validUntil, voucherNonce, subjectHash, maxCostWei, badSignature);
        userOp.paymasterAndData = abi.encodePacked(address(paymaster), PM_VERIFICATION_GAS, PM_POSTOP_GAS, paymasterData);

        bytes32 userOpHash = entryPoint.getUserOpHash(userOp);
        userOp.signature = _sign(OWNER_KEY, MessageHashUtils.toEthSignedMessageHash(userOpHash));

        PackedUserOperation[] memory ops = new PackedUserOperation[](1);
        ops[0] = userOp;

        // EntryPoint's own validation-data check treats a paymaster
        // sig-failure as "AA34 signature error" during handleOps (not a
        // silent 200) - see EntryPoint.sol's
        // _validateAccountAndPaymasterValidationData.
        vm.expectRevert(abi.encodeWithSignature("FailedOp(uint256,string)", 0, "AA34 signature error"));
        entryPoint.handleOps(ops, BENEFICIARY);
    }
}
