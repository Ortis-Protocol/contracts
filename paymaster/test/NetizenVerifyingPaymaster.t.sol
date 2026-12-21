// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {EntryPoint} from "@account-abstraction/contracts/core/EntryPoint.sol";
import {IEntryPoint} from "@account-abstraction/contracts/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "@account-abstraction/contracts/interfaces/PackedUserOperation.sol";
import {UserOperationLib} from "@account-abstraction/contracts/core/UserOperationLib.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {NetizenVerifyingPaymaster} from "../src/NetizenVerifyingPaymaster.sol";

/// @dev Unit tests for NetizenVerifyingPaymaster. Every test that exercises
///      `validatePaymasterUserOp` prank-calls as the EntryPoint directly,
///      mirroring the pattern used by eth-infinitism's own VerifyingPaymaster
///      tests: the goal is to isolate paymaster validation logic from the
///      full handleOps/bundler simulation stack, not to re-test EntryPoint.
contract NetizenVerifyingPaymasterTest is Test {
    EntryPoint internal entryPoint;
    NetizenVerifyingPaymaster internal paymaster;

    uint256 internal constant SPONSOR_KEY = 0xA11CE;
    address internal sponsorSigner;

    uint256 internal constant OTHER_KEY = 0xB0B;
    address internal otherSigner;

    address internal constant SENDER = address(0x5EDE5);
    address internal constant SENDER_2 = address(0x5EDE6);

    /// @dev secp256k1 curve order, used to construct malleated ("high-s")
    ///      signatures for I-1's non-reverting-signature-failure tests.
    uint256 internal constant SECP256K1_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141;

    /// @dev The vector fixture's `verifyingContract` is a CREATE address
    ///      pinned to this synthetic deployer at a fixed nonce (see
    ///      `_deployVectorPaymaster`) so the fixture is reproducible without
    ///      depending on any real chain deployment.
    address internal constant VECTOR_DEPLOYER = address(0xBEEF);

    function setUp() public {
        entryPoint = new EntryPoint();
        sponsorSigner = vm.addr(SPONSOR_KEY);
        otherSigner = vm.addr(OTHER_KEY);
        paymaster = new NetizenVerifyingPaymaster(IEntryPoint(address(entryPoint)), sponsorSigner);
    }

    // ---------------------------------------------------------------
    // Helpers
    // ---------------------------------------------------------------

    function _packUint128Pair(uint256 hi, uint256 lo) internal pure returns (bytes32) {
        return bytes32((hi << 128) | lo);
    }

    function _baseUserOp(address sender, uint256 nonce, bytes memory callData)
        internal
        pure
        returns (PackedUserOperation memory userOp)
    {
        userOp = PackedUserOperation({
            sender: sender,
            nonce: nonce,
            initCode: "",
            callData: callData,
            accountGasLimits: _packUint128Pair(100_000, 200_000),
            preVerificationGas: 21_000,
            gasFees: _packUint128Pair(1 gwei, 2 gwei),
            paymasterAndData: "",
            signature: ""
        });
    }

    function _paymasterHeader(uint128 verificationGasLimit, uint128 postOpGasLimit)
        internal
        view
        returns (bytes memory)
    {
        return abi.encodePacked(address(paymaster), verificationGasLimit, postOpGasLimit);
    }

    function _voucherDigest(
        PackedUserOperation memory userOp,
        bytes32 subjectHash,
        uint256 maxCostWei,
        uint48 validAfter,
        uint48 validUntil,
        bytes32 voucherNonce
    ) internal view returns (bytes32) {
        bytes32 stableHash = paymaster.hashStableFields(userOp);
        return
            paymaster.hashSponsorshipVoucher(stableHash, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce);
    }

    function _sign(uint256 privateKey, bytes32 digest) internal pure returns (bytes memory) {
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(privateKey, digest);
        return abi.encodePacked(r, s, v);
    }

    /// @dev First `len` bytes of a `bytes memory` value. Solidity's `[a:b]`
    ///      slice sugar only works on calldata, so this is the memory
    ///      equivalent, used to build a truncated `paymasterData` tail.
    function _memoryPrefix(bytes memory data, uint256 len) internal pure returns (bytes memory out) {
        out = new bytes(len);
        for (uint256 i = 0; i < len; i++) {
            out[i] = data[i];
        }
    }

    /// @dev `data[start:]` for a `bytes memory` value - used to pull the
    ///      paymasterData tail back out of a fully-assembled paymasterAndData
    ///      so it can be re-packed behind a deliberately-tampered header.
    function _memorySuffix(bytes memory data, uint256 start) internal pure returns (bytes memory out) {
        out = new bytes(data.length - start);
        for (uint256 i = 0; i < out.length; i++) {
            out[i] = data[start + i];
        }
    }

    /// @dev Builds a fully-formed userOp (paymasterAndData included) signed by `signerKey`.
    function _buildSignedUserOp(
        address sender,
        uint256 nonce,
        bytes memory callData,
        uint256 signerKey,
        bytes32 subjectHash,
        uint256 maxCostWei,
        uint48 validAfter,
        uint48 validUntil,
        bytes32 voucherNonce
    ) internal view returns (PackedUserOperation memory userOp) {
        userOp = _baseUserOp(sender, nonce, callData);
        // Wire a placeholder paymasterAndData first so hashStableFields sees the
        // real paymasterVerificationGasLimit / paymasterPostOpGasLimit fields.
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), new bytes(0));

        bytes32 digest = _voucherDigest(userOp, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce);
        bytes memory signature = _sign(signerKey, digest);

        bytes memory paymasterData =
            abi.encode(validAfter, validUntil, voucherNonce, subjectHash, maxCostWei, signature);
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), paymasterData);
    }

    function _validate(PackedUserOperation memory userOp, uint256 maxCost)
        internal
        returns (bytes memory context, uint256 validationData)
    {
        vm.prank(address(entryPoint));
        return paymaster.validatePaymasterUserOp(userOp, bytes32(uint256(0xdead)), maxCost);
    }

    function _sigFailed(uint256 validationData) internal pure returns (bool) {
        return uint160(validationData) == 1;
    }

    // ---------------------------------------------------------------
    // 1. Correctly signed voucher validates
    // ---------------------------------------------------------------

    function test_validVoucherValidates() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-1");
        bytes32 subjectHash = keccak256("subject-1");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        (bytes memory context, uint256 validationData) = _validate(userOp, 0.5 ether);

        assertEq(context.length, 0, "context must be empty");
        assertFalse(_sigFailed(validationData), "signature must validate");

        uint256 gotValidUntil = uint256(uint48(validationData >> 160));
        uint256 gotValidAfter = uint256(uint48(validationData >> (160 + 48)));
        assertEq(gotValidUntil, validUntil, "validUntil must round-trip through validationData");
        assertEq(gotValidAfter, validAfter, "validAfter must round-trip through validationData");
    }

    // ---------------------------------------------------------------
    // 2. Wrong signer -> SIG_VALIDATION_FAILED, no revert
    // ---------------------------------------------------------------

    function test_wrongSignerFailsWithoutReverting() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-2");
        bytes32 subjectHash = keccak256("subject-2");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", OTHER_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        (, uint256 validationData) = _validate(userOp, 0.5 ether);

        assertTrue(_sigFailed(validationData), "voucher signed by non-sponsor must fail validation, not revert");
    }

    // ---------------------------------------------------------------
    // 2b. Non-canonical / malformed signatures fail without reverting
    //     (I-1: OZ 5.0.2 ECDSA.recover REVERTS on these; ECDSA.tryRecover
    //     does not - this is what a dummy signature used for
    //     eth_estimateUserOperationGas gas estimation would hit).
    // ---------------------------------------------------------------

    function test_malleatedHighSSignatureFailsWithoutReverting() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-malleated");
        bytes32 subjectHash = keccak256("subject-malleated");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _baseUserOp(SENDER, 0, hex"1234");
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), new bytes(0));
        bytes32 digest = _voucherDigest(userOp, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(SPONSOR_KEY, digest);

        // A genuine, valid-under-raw-ecrecover signature over the correct
        // digest, in its non-canonical (upper-half-order s) form: s' = N - s,
        // v flipped. OZ's ECDSA rejects this as malleable. A naive
        // `ECDSA.recover` call reverts here; `tryRecover` must not.
        bytes32 malleatedS = bytes32(SECP256K1_N - uint256(s));
        uint8 malleatedV = v == 27 ? 28 : 27;
        bytes memory malleatedSignature = abi.encodePacked(r, malleatedS, malleatedV);

        bytes memory paymasterData =
            abi.encode(validAfter, validUntil, voucherNonce, subjectHash, maxCostWei, malleatedSignature);
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), paymasterData);

        (, uint256 validationData) = _validate(userOp, 0.5 ether);

        assertTrue(_sigFailed(validationData), "a malleated (high-s) signature must fail validation, not revert");
    }

    function test_signatureWithInvalidVFailsWithoutReverting() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-badv");
        bytes32 subjectHash = keccak256("subject-badv");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _baseUserOp(SENDER, 0, hex"1234");
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), new bytes(0));
        bytes32 digest = _voucherDigest(userOp, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce);
        (, bytes32 r, bytes32 s) = vm.sign(SPONSOR_KEY, digest);

        // v outside {27,28}: raw `ecrecover` returns address(0) for this,
        // which ECDSA.tryRecover reports as RecoverError.InvalidSignature
        // (not a revert) - unlike ECDSA.recover, which throws.
        bytes memory badVSignature = abi.encodePacked(r, s, uint8(29));

        bytes memory paymasterData =
            abi.encode(validAfter, validUntil, voucherNonce, subjectHash, maxCostWei, badVSignature);
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), paymasterData);

        (, uint256 validationData) = _validate(userOp, 0.5 ether);

        assertTrue(_sigFailed(validationData), "a signature with v outside {27,28} must fail validation, not revert");
    }

    // ---------------------------------------------------------------
    // 2c. Malformed paymasterData length fails without reverting (M-1)
    // ---------------------------------------------------------------

    function test_truncatedPaymasterDataFailsWithoutReverting() public {
        (PackedUserOperation memory userOp, bytes memory fullPaymasterData) = _validSignedFixtureWithTail();
        assertEq(fullPaymasterData.length, 320, "sanity: a well-formed voucher tail is 320 bytes");

        bytes memory truncated = _memoryPrefix(fullPaymasterData, 319);
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), truncated);

        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(
            _sigFailed(validationData), "a truncated (319-byte) paymasterData tail must fail validation, not revert"
        );
    }

    function test_oversizedPaymasterDataFailsWithoutReverting() public {
        (PackedUserOperation memory userOp, bytes memory fullPaymasterData) = _validSignedFixtureWithTail();

        bytes memory oversized = bytes.concat(fullPaymasterData, hex"00");
        userOp.paymasterAndData = abi.encodePacked(_paymasterHeader(80_000, 40_000), oversized);

        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(
            _sigFailed(validationData), "an oversized (321-byte) paymasterData tail must fail validation, not revert"
        );
    }

    // ---------------------------------------------------------------
    // 2d. validUntil == 0 is rejected loudly, not silently treated as
    //     "valid forever" (M-2). Only the trusted sponsor signer can ever
    //     produce this - tampering it breaks the signature first - so a
    //     revert here is not attacker-reachable.
    // ---------------------------------------------------------------

    function test_zeroValidUntilReverts() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = 0;
        bytes32 voucherNonce = keccak256("voucher-zero-validuntil");
        bytes32 subjectHash = keccak256("subject-zero-validuntil");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        vm.prank(address(entryPoint));
        vm.expectRevert(bytes("NetizenVerifyingPaymaster: validUntil must be nonzero"));
        paymaster.validatePaymasterUserOp(userOp, bytes32(uint256(0xdead)), 0.5 ether);
    }

    // ---------------------------------------------------------------
    // 3. Replay: same sender + nonce fails the second time
    // ---------------------------------------------------------------

    function test_replaySameSenderFailsSecondTime() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-3");
        bytes32 subjectHash = keccak256("subject-3");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        (, uint256 firstValidationData) = _validate(userOp, 0.5 ether);
        assertFalse(_sigFailed(firstValidationData), "first use must validate");
        assertTrue(paymaster.usedVoucherNonces(SENDER, voucherNonce), "nonce must be consumed during validation");

        (, uint256 secondValidationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(secondValidationData), "replay of the same (sender, nonce) must fail");
    }

    // ---------------------------------------------------------------
    // 4. Same nonce, different sender: independent
    // ---------------------------------------------------------------

    function test_sameNonceDifferentSenderIsIndependent() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-4");
        bytes32 subjectHash = keccak256("subject-4");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOpA = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );
        PackedUserOperation memory userOpB = _buildSignedUserOp(
            SENDER_2, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        (, uint256 dataA) = _validate(userOpA, 0.5 ether);
        assertFalse(_sigFailed(dataA), "sender A must validate");

        (, uint256 dataB) = _validate(userOpB, 0.5 ether);
        assertFalse(_sigFailed(dataB), "same nonce for a different sender must be independent and still validate");
    }

    // ---------------------------------------------------------------
    // 5. maxCost above the voucher's budget is rejected
    // ---------------------------------------------------------------

    function test_maxCostAboveBudgetIsRejected() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-5");
        bytes32 subjectHash = keccak256("subject-5");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        (, uint256 validationData) = _validate(userOp, maxCostWei + 1);

        assertTrue(_sigFailed(validationData), "userOp maxCost exceeding the voucher's maxCostWei must be rejected");
        assertFalse(
            paymaster.usedVoucherNonces(SENDER, voucherNonce),
            "a rejected-for-budget voucher must not consume its nonce"
        );
    }

    // ---------------------------------------------------------------
    // 6. Tampering with any covered field invalidates the signature
    // ---------------------------------------------------------------

    function test_tamperedCallDataInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.callData = hex"deadbeef";
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering callData must invalidate the signature");
    }

    function test_tamperedInitCodeInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.initCode = hex"beef";
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering initCode must invalidate the signature");
    }

    function test_tamperedSenderInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.sender = SENDER_2;
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering sender must invalidate the signature");
    }

    function test_tamperedNonceInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.nonce = 999;
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering the account nonce must invalidate the signature");
    }

    function test_tamperedPreVerificationGasInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.preVerificationGas = 999_999;
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering preVerificationGas must invalidate the signature");
    }

    function test_tamperedGasFeesInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.gasFees = _packUint128Pair(9 gwei, 9 gwei);
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering gasFees must invalidate the signature");
    }

    function test_tamperedCallGasLimitInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        userOp.accountGasLimits = _packUint128Pair(100_000, 999_999);
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(_sigFailed(validationData), "tampering the packed callGasLimit must invalidate the signature");
    }

    /// @dev M-6: `paymasterVerificationGasLimit`/`paymasterPostOpGasLimit`
    ///      are the only `hashStableFields` inputs that are unpacked out of
    ///      raw bytes (`paymasterAndData[20:52]`) rather than read directly
    ///      as PackedUserOperation struct fields - the likeliest place a
    ///      Solidity/TypeScript implementation could quietly diverge, so they
    ///      get their own tamper tests rather than riding on the others.
    function test_tamperedPaymasterVerificationGasLimitInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        bytes memory tail = _memorySuffix(userOp.paymasterAndData, UserOperationLib.PAYMASTER_DATA_OFFSET);
        userOp.paymasterAndData = abi.encodePacked(address(paymaster), uint128(999_999), uint128(40_000), tail);
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(
            _sigFailed(validationData),
            "tampering the packed paymasterVerificationGasLimit must invalidate the signature"
        );
    }

    function test_tamperedPaymasterPostOpGasLimitInvalidatesSignature() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();
        bytes memory tail = _memorySuffix(userOp.paymasterAndData, UserOperationLib.PAYMASTER_DATA_OFFSET);
        userOp.paymasterAndData = abi.encodePacked(address(paymaster), uint128(80_000), uint128(999_999), tail);
        (, uint256 validationData) = _validate(userOp, 0.5 ether);
        assertTrue(
            _sigFailed(validationData), "tampering the packed paymasterPostOpGasLimit must invalidate the signature"
        );
    }

    function _validSignedFixture() internal view returns (PackedUserOperation memory userOp, bytes32 voucherNonce) {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        voucherNonce = keccak256("voucher-tamper");
        bytes32 subjectHash = keccak256("subject-tamper");
        uint256 maxCostWei = 1 ether;

        userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );
    }

    /// @dev Same fixed voucher as `_validSignedFixture`, but also returns the
    ///      raw 320-byte paymasterData tail (pre-header) so M-1's malformed-
    ///      length tests can truncate/pad it directly.
    function _validSignedFixtureWithTail()
        internal
        view
        returns (PackedUserOperation memory userOp, bytes memory paymasterDataTail)
    {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-tail");
        bytes32 subjectHash = keccak256("subject-tail");
        uint256 maxCostWei = 1 ether;

        userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );
        paymasterDataTail = _memorySuffix(userOp.paymasterAndData, UserOperationLib.PAYMASTER_DATA_OFFSET);
    }

    // ---------------------------------------------------------------
    // 7. validAfter/validUntil are packed into validationData
    // ---------------------------------------------------------------

    function test_validityWindowIsPackedIntoValidationData() public {
        uint48 validAfter = uint48(block.timestamp + 10);
        uint48 validUntil = uint48(block.timestamp + 999);
        bytes32 voucherNonce = keccak256("voucher-7");
        bytes32 subjectHash = keccak256("subject-7");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        (, uint256 validationData) = _validate(userOp, 0.5 ether);

        assertFalse(_sigFailed(validationData));
        assertEq(uint256(uint48(validationData >> 160)), validUntil);
        assertEq(uint256(uint48(validationData >> (160 + 48))), validAfter);
    }

    // ---------------------------------------------------------------
    // 8. Only EntryPoint may call validatePaymasterUserOp
    // ---------------------------------------------------------------

    function test_onlyEntryPointCanValidate() public {
        (PackedUserOperation memory userOp,) = _validSignedFixture();

        vm.prank(address(0xBADBAD));
        vm.expectRevert(bytes("Sender not EntryPoint"));
        paymaster.validatePaymasterUserOp(userOp, bytes32(uint256(0xdead)), 0.5 ether);
    }

    // ---------------------------------------------------------------
    // 9. Owner can rotate the sponsor signer; a non-owner cannot
    // ---------------------------------------------------------------

    function test_ownerCanRotateSponsorSigner() public {
        address newSigner = vm.addr(0xC0FFEE);
        paymaster.setSponsorSigner(newSigner);
        assertEq(paymaster.sponsorSigner(), newSigner);

        // And the new signer's vouchers now validate, the old one's stop.
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-rotated");
        bytes32 subjectHash = keccak256("subject-rotated");
        uint256 maxCostWei = 1 ether;

        PackedUserOperation memory userOpOld = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );
        (, uint256 oldData) = _validate(userOpOld, 0.5 ether);
        assertTrue(_sigFailed(oldData), "the old sponsor key must no longer validate after rotation");

        PackedUserOperation memory userOpNew = _buildSignedUserOp(
            SENDER, 0, hex"1234", 0xC0FFEE, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );
        (, uint256 newData) = _validate(userOpNew, 0.5 ether);
        assertFalse(_sigFailed(newData), "the new sponsor key must validate after rotation");
    }

    function test_nonOwnerCannotRotateSponsorSigner() public {
        address stranger = address(0xDEADBEEF);
        vm.prank(stranger);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, stranger));
        paymaster.setSponsorSigner(otherSigner);
    }

    // ---------------------------------------------------------------
    // 10. UserOpSponsored carries userOpHash (M-8), so the node can
    //     reconcile spend by joining on that one key instead of sender plus
    //     log ordering against EntryPoint's own UserOperationEvent.
    // ---------------------------------------------------------------

    function test_sponsoredEventIncludesUserOpHash() public {
        uint48 validAfter = uint48(block.timestamp);
        uint48 validUntil = uint48(block.timestamp + 1 hours);
        bytes32 voucherNonce = keccak256("voucher-event");
        bytes32 subjectHash = keccak256("subject-event");
        uint256 maxCostWei = 1 ether;
        uint256 maxCost = 0.5 ether;
        // Matches the hardcoded userOpHash `_validate()` passes through.
        bytes32 userOpHash = bytes32(uint256(0xdead));

        PackedUserOperation memory userOp = _buildSignedUserOp(
            SENDER, 0, hex"1234", SPONSOR_KEY, subjectHash, maxCostWei, validAfter, validUntil, voucherNonce
        );

        vm.expectEmit(true, true, true, true, address(paymaster));
        emit NetizenVerifyingPaymaster.UserOpSponsored(
            SENDER, voucherNonce, userOpHash, subjectHash, maxCostWei, maxCost
        );

        _validate(userOp, maxCost);
    }

    // ---------------------------------------------------------------
    // Golden vector: contract reproduces the recorded digest & accepts
    // the recorded signature (cross-language contract for Task 2).
    // ---------------------------------------------------------------

    /// @dev Grouped into a struct (one memory pointer) rather than ~18 top
    ///      level locals, to avoid "stack too deep" alongside the calldata
    ///      PackedUserOperation this test also builds.
    struct VoucherVector {
        address sender;
        uint256 nonce;
        bytes initCode;
        bytes callData;
        bytes32 accountGasLimits;
        uint256 preVerificationGas;
        bytes32 gasFees;
        uint128 paymasterVerificationGasLimit;
        uint128 paymasterPostOpGasLimit;
        uint256 maxCostWei;
        uint48 validAfter;
        uint48 validUntil;
        bytes32 voucherNonce;
        bytes32 subjectHash;
        bytes32 expectedStableHash;
        bytes32 expectedDigest;
        bytes signature;
        bytes paymasterData;
        bytes paymasterAndData;
        address signerAddress;
        address verifyingContract;
        address entryPoint;
    }

    function _loadVector() internal view returns (VoucherVector memory v) {
        string memory json = vm.readFile("test/fixtures/voucher-vector.json");

        v.sender = vm.parseJsonAddress(json, ".userOp.sender");
        v.nonce = vm.parseJsonUint(json, ".userOp.nonce");
        v.initCode = vm.parseJsonBytes(json, ".userOp.initCode");
        v.callData = vm.parseJsonBytes(json, ".userOp.callData");
        v.accountGasLimits = vm.parseJsonBytes32(json, ".userOp.accountGasLimits");
        v.preVerificationGas = vm.parseJsonUint(json, ".userOp.preVerificationGas");
        v.gasFees = vm.parseJsonBytes32(json, ".userOp.gasFees");
        v.paymasterVerificationGasLimit = uint128(vm.parseJsonUint(json, ".userOp.paymasterVerificationGasLimit"));
        v.paymasterPostOpGasLimit = uint128(vm.parseJsonUint(json, ".userOp.paymasterPostOpGasLimit"));

        v.maxCostWei = vm.parseJsonUint(json, ".voucher.maxCostWei");
        v.validAfter = uint48(vm.parseJsonUint(json, ".voucher.validAfter"));
        v.validUntil = uint48(vm.parseJsonUint(json, ".voucher.validUntil"));
        v.voucherNonce = vm.parseJsonBytes32(json, ".voucher.voucherNonce");
        v.subjectHash = vm.parseJsonBytes32(json, ".voucher.subjectHash");

        v.expectedStableHash = vm.parseJsonBytes32(json, ".hashStableFields");
        v.expectedDigest = vm.parseJsonBytes32(json, ".eip712Digest");
        v.signature = vm.parseJsonBytes(json, ".signature");
        v.paymasterData = vm.parseJsonBytes(json, ".paymasterData");
        v.paymasterAndData = vm.parseJsonBytes(json, ".paymasterAndData");
        v.signerAddress = vm.parseJsonAddress(json, ".signerAddress");
        v.verifyingContract = vm.parseJsonAddress(json, ".domain.verifyingContract");
        v.entryPoint = vm.parseJsonAddress(json, ".entryPoint");
    }

    /// @dev M-5: uses the fixture's own recorded `paymasterAndData` directly
    ///      rather than re-concatenating `_paymasterHeader()` (which points
    ///      at `setUp()`'s unrelated `paymaster`, not `vectorPaymaster`) with
    ///      the tail. This is the only place a fully well-formed,
    ///      byte-correct `paymasterAndData` gets exercised end to end - the
    ///      exact bytes Task 2 must also reproduce.
    function _vectorUserOp(VoucherVector memory v) internal pure returns (PackedUserOperation memory userOp) {
        userOp = PackedUserOperation({
            sender: v.sender,
            nonce: v.nonce,
            initCode: v.initCode,
            callData: v.callData,
            accountGasLimits: v.accountGasLimits,
            preVerificationGas: v.preVerificationGas,
            gasFees: v.gasFees,
            paymasterAndData: v.paymasterAndData,
            signature: ""
        });
    }

    /// @dev Reproduces the exact deployment sequence the fixture-generation
    ///      script used (VECTOR_DEPLOYER deploys a throwaway EntryPoint at
    ///      nonce 0, then the paymaster at nonce 1) so the resulting
    ///      contract address - and therefore the EIP-712 domain's
    ///      `verifyingContract` - lands on the exact address recorded in
    ///      `domain.verifyingContract` in the fixture, without needing any
    ///      real chain deployment.
    function _deployVectorPaymaster(address signer)
        internal
        returns (NetizenVerifyingPaymaster vectorPaymaster, address vectorEntryPoint)
    {
        vm.prank(VECTOR_DEPLOYER);
        EntryPoint freshEntryPoint = new EntryPoint();

        vm.prank(VECTOR_DEPLOYER);
        vectorPaymaster = new NetizenVerifyingPaymaster(IEntryPoint(address(freshEntryPoint)), signer);

        vectorEntryPoint = address(freshEntryPoint);
    }

    /// @dev Stronger than "recovers to the right address": re-signing the
    ///      reproduced digest with the recorded private key must yield the
    ///      exact same signature bytes recorded in the vector. Split out so
    ///      the caller doesn't accumulate its locals on top of its own.
    function _assertResigningReproducesRecordedSignature(bytes32 digest, bytes memory expectedSignature)
        internal
        view
    {
        string memory json = vm.readFile("test/fixtures/voucher-vector.json");
        uint256 signerPrivateKey = uint256(vm.parseJsonBytes32(json, ".signerPrivateKey"));
        (uint8 sigV, bytes32 sigR, bytes32 sigS) = vm.sign(signerPrivateKey, digest);
        assertEq(
            abi.encodePacked(sigR, sigS, sigV),
            expectedSignature,
            "re-signing the reproduced digest with the recorded key must match the recorded signature bytes"
        );
    }

    function test_goldenVectorDigestAndSignature() public {
        VoucherVector memory v = _loadVector();

        (NetizenVerifyingPaymaster vectorPaymaster, address vectorEntryPoint) = _deployVectorPaymaster(v.signerAddress);
        assertEq(
            address(vectorPaymaster),
            v.verifyingContract,
            "vector deployment must reproduce the fixture's recorded verifyingContract"
        );
        assertEq(vectorEntryPoint, v.entryPoint, "vector deployment must reproduce the fixture's recorded entryPoint");

        // M-5: the recorded `paymasterAndData` must itself be the exact
        // concatenation of the other recorded pieces - otherwise the JSON's
        // separate fields and its "complete" field could silently diverge,
        // and Task 2 could byte-match against a value nothing else agrees with.
        assertEq(
            v.paymasterAndData,
            abi.encodePacked(
                v.verifyingContract, v.paymasterVerificationGasLimit, v.paymasterPostOpGasLimit, v.paymasterData
            ),
            "recorded paymasterAndData must equal verifyingContract ++ gas limits ++ paymasterData"
        );

        PackedUserOperation memory userOp = _vectorUserOp(v);

        bytes32 stableHash = vectorPaymaster.hashStableFields(userOp);
        assertEq(stableHash, v.expectedStableHash, "contract hashStableFields must match the recorded vector");

        bytes32 digest = vectorPaymaster.hashSponsorshipVoucher(
            stableHash, v.subjectHash, v.maxCostWei, v.validAfter, v.validUntil, v.voucherNonce
        );
        assertEq(digest, v.expectedDigest, "contract EIP-712 digest must match the recorded vector");

        address recovered = _recoverForTest(digest, v.signature);
        assertEq(recovered, v.signerAddress, "recorded signature must recover to the recorded signer address");

        _assertResigningReproducesRecordedSignature(digest, v.signature);

        vm.prank(vectorEntryPoint);
        (, uint256 validationData) =
            vectorPaymaster.validatePaymasterUserOp(userOp, bytes32(uint256(0xdead)), v.maxCostWei);
        assertFalse(_sigFailed(validationData), "the contract must accept the recorded voucher signature");
    }

    function _recoverForTest(bytes32 digest, bytes memory signature) internal pure returns (address) {
        require(signature.length == 65, "bad sig length");
        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := mload(add(signature, 0x20))
            s := mload(add(signature, 0x40))
            v := byte(0, mload(add(signature, 0x60)))
        }
        return ecrecover(digest, v, r, s);
    }
}
