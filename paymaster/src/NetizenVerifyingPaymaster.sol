// SPDX-License-Identifier: GPL-3.0
pragma solidity ^0.8.28;

/* solhint-disable reason-string */

import {BasePaymaster} from "@account-abstraction/contracts/core/BasePaymaster.sol";
import {IEntryPoint} from "@account-abstraction/contracts/interfaces/IEntryPoint.sol";
import {PackedUserOperation} from "@account-abstraction/contracts/interfaces/PackedUserOperation.sol";
import {UserOperationLib} from "@account-abstraction/contracts/core/UserOperationLib.sol";
import {_packValidationData} from "@account-abstraction/contracts/core/Helpers.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";

/// @title NetizenVerifyingPaymaster
/// @notice ERC-4337 (EntryPoint v0.7) verifying paymaster. A trusted off-chain
///         sponsor signs an EIP-712 "SponsorshipVoucher" committing to pay for
///         a specific userOp, up to a fixed budget, within a validity window.
///         This contract checks that signature during validation and burns
///         the voucher's nonce so it cannot be redeemed twice.
///
/// @dev DEPLOYMENT PRECONDITION: this paymaster MUST be staked with the
///      EntryPoint (`addStake`, inherited from BasePaymaster) before it is
///      used in production. `usedVoucherNonces` is written from inside
///      `validatePaymasterUserOp` (validation-time, not `postOp`). Under
///      ERC-7562, a STAKED entity may freely read/write its OWN contract's
///      storage during validation - that staked-entity rule, and nothing
///      else, is what makes this write legal. `usedVoucherNonces` is a
///      double mapping (`sender => nonce => bool`); ERC-7562's narrower
///      allowance for UNSTAKED entities only covers single-level
///      `mapping(address => value)` slots keyed by the sender, not a nested
///      mapping like this one, so keying by sender does not substitute for
///      staking here - it only isolates one member's nonces from another's
///      (see the mapping's own doc comment). Deploy unstaked and every
///      userOp using this paymaster will be dropped by ERC-7562 bundlers, or
///      at best rate-limited to one op per sender in the mempool. See
///      README.md for the exact `addStake` call to run after deployment.
///
/// @dev LICENSE: GPL-3.0. This contract inherits `BasePaymaster`, and both
///      `BasePaymaster` and the `IPaymaster`/`PackedUserOperation` types it
///      (and we) depend on are themselves licensed GPL-3.0 by
///      eth-infinitism/account-abstraction (verified against the actual SPDX
///      headers in `lib/account-abstraction/contracts/{core,interfaces}/*.sol`,
///      not assumed). Implementing `IPaymaster` directly instead of inheriting
///      `BasePaymaster` would not change this: `IPaymaster.sol` and
///      `PackedUserOperation.sol` are themselves GPL-3.0, and this contract
///      must import at least one of them to speak the paymaster ABI at all.
///      So there is no permissively-licensed path here regardless of which
///      base is chosen, and we take the path that also gives us
///      deposit/stake/withdraw and the EntryPoint-only guard for free:
///      inheriting `BasePaymaster`.
contract NetizenVerifyingPaymaster is BasePaymaster, EIP712 {
    /// @dev keccak256(
    ///   "SponsorshipVoucher(bytes32 userOpHash,bytes32 subjectHash,uint256 maxCostWei,uint48 validAfter,uint48 validUntil,bytes32 nonce)"
    /// )
    bytes32 public constant SPONSORSHIP_VOUCHER_TYPEHASH = keccak256(
        "SponsorshipVoucher(bytes32 userOpHash,bytes32 subjectHash,uint256 maxCostWei,uint48 validAfter,uint48 validUntil,bytes32 nonce)"
    );

    /// @notice The address whose signature over a SponsorshipVoucher is trusted.
    address public sponsorSigner;

    /// @notice Sender-keyed voucher-nonce replay guard.
    /// @dev Legality of writing this during validation comes from this
    ///      contract being a STAKED ERC-7562 entity (see the contract-level
    ///      dev doc) - keying by `sender` first contributes nothing to that.
    ///      What sender-first keying DOES buy: two different members can
    ///      reuse the same raw `voucherNonce` value without colliding, since
    ///      each sender gets its own nonce namespace.
    mapping(address sender => mapping(bytes32 voucherNonce => bool used)) public usedVoucherNonces;

    /// @notice Emitted once a voucher is accepted during validation, so the
    ///         issuing node can reconcile actual spend against its reservation
    ///         by joining on `userOpHash` alone (EntryPoint's own
    ///         `UserOperationEvent` also carries it).
    event UserOpSponsored(
        address indexed sender,
        bytes32 indexed voucherNonce,
        bytes32 indexed userOpHash,
        bytes32 subjectHash,
        uint256 maxCostWei,
        uint256 maxCost
    );

    event SponsorSignerUpdated(address indexed previousSigner, address indexed newSigner);

    /// @dev Decoded paymasterData tail, grouped into one struct so
    ///      `_validatePaymasterUserOp` holds a single memory pointer instead
    ///      of six separate locals - avoids "stack too deep" alongside the
    ///      calldata `userOp` struct and the EntryPoint's other parameters.
    struct SponsorshipVoucherData {
        uint48 validAfter;
        uint48 validUntil;
        bytes32 voucherNonce;
        bytes32 subjectHash;
        uint256 maxCostWei;
        bytes signature;
    }

    constructor(IEntryPoint entryPoint_, address sponsorSigner_)
        BasePaymaster(entryPoint_)
        EIP712("NetizenSponsorship", "2")
    {
        require(sponsorSigner_ != address(0), "NetizenVerifyingPaymaster: zero sponsor signer");
        sponsorSigner = sponsorSigner_;
    }

    /// @notice Owner-only rotation of the trusted sponsor signer.
    function setSponsorSigner(address newSigner) external onlyOwner {
        require(newSigner != address(0), "NetizenVerifyingPaymaster: zero sponsor signer");
        emit SponsorSignerUpdated(sponsorSigner, newSigner);
        sponsorSigner = newSigner;
    }

    /// @notice Hash of the userOp's stable fields: everything EXCEPT its own
    ///         `signature` and the `paymasterAndData` tail after the fixed
    ///         52-byte header. This is what the voucher signs in place of
    ///         EntryPoint's `userOpHash` - the real `userOpHash` covers
    ///         `paymasterAndData` in full, which would include this very
    ///         signature, so signing it would be circular.
    /// @dev Exposed as a public view so the TypeScript signer (Task 2) can be
    ///      tested against byte-identical output.
    function hashStableFields(PackedUserOperation calldata userOp) public pure returns (bytes32) {
        return keccak256(
            abi.encode(
                userOp.sender,
                userOp.nonce,
                keccak256(userOp.initCode),
                keccak256(userOp.callData),
                userOp.accountGasLimits,
                userOp.preVerificationGas,
                userOp.gasFees,
                UserOperationLib.unpackPaymasterVerificationGasLimit(userOp),
                UserOperationLib.unpackPostOpGasLimit(userOp)
            )
        );
    }

    /// @notice The EIP-712 digest of a SponsorshipVoucher, given the
    ///         `hashStableFields` output as its `userOpHash` field.
    /// @dev Exposed publicly so both Foundry tests and the TypeScript signer
    ///      can reproduce the exact digest that gets signed/verified.
    function hashSponsorshipVoucher(
        bytes32 userOpHash,
        bytes32 subjectHash,
        uint256 maxCostWei,
        uint48 validAfter,
        uint48 validUntil,
        bytes32 nonce
    ) public view returns (bytes32) {
        bytes32 structHash = keccak256(
            abi.encode(SPONSORSHIP_VOUCHER_TYPEHASH, userOpHash, subjectHash, maxCostWei, validAfter, validUntil, nonce)
        );
        return _hashTypedDataV4(structHash);
    }

    /// @dev Decodes the paymasterData tail (everything after the fixed 52-byte
    ///      EntryPoint v0.7 header of `paymasterAndData`), WITHOUT ever
    ///      reverting - `ok == false` signals "not a voucher we can parse",
    ///      which the caller must turn into `SIG_VALIDATION_FAILED`, not a
    ///      revert. A well-formed voucher's `paymasterData` is always exactly
    ///      320 bytes (6 head words = 192 bytes, plus a 65-byte `bytes
    ///      signature` ABI-encoded as a 32-byte length word + 96 bytes of
    ///      32-byte-padded data). We deliberately do NOT call `abi.decode`
    ///      here: `abi.decode` reverts if the tail's internal offset/length
    ///      words are inconsistent even when the *outer* length is exactly
    ///      right, which would reopen the same griefing hole this function
    ///      exists to close. Instead we read the fixed head words directly
    ///      via `calldataload` (which never reverts - it zero-pads past the
    ///      end of calldata) and slice the signature from its fixed offset.
    function _decodeVoucher(bytes calldata paymasterAndData)
        private
        pure
        returns (bool ok, SponsorshipVoucherData memory voucher)
    {
        if (paymasterAndData.length < UserOperationLib.PAYMASTER_DATA_OFFSET) {
            return (false, voucher);
        }
        bytes calldata paymasterData = paymasterAndData[UserOperationLib.PAYMASTER_DATA_OFFSET:];
        if (paymasterData.length != 320) {
            return (false, voucher);
        }

        uint256 word0;
        uint256 word1;
        bytes32 word2;
        bytes32 word3;
        uint256 word4;
        assembly {
            word0 := calldataload(paymasterData.offset)
            word1 := calldataload(add(paymasterData.offset, 32))
            word2 := calldataload(add(paymasterData.offset, 64))
            word3 := calldataload(add(paymasterData.offset, 96))
            word4 := calldataload(add(paymasterData.offset, 128))
        }

        voucher.validAfter = uint48(word0);
        voucher.validUntil = uint48(word1);
        voucher.voucherNonce = word2;
        voucher.subjectHash = word3;
        voucher.maxCostWei = word4;
        // Head (192) + length word (32) = 224; the signature's 65 bytes of
        // actual data start there, regardless of what the length word says.
        voucher.signature = paymasterData[224:289];

        return (true, voucher);
    }

    /// @inheritdoc BasePaymaster
    /// @dev Called only via `validatePaymasterUserOp`, which BasePaymaster has
    ///      already gated to `msg.sender == entryPoint` before reaching here.
    ///      Never reverts on ANY attacker-reachable input - not a bad
    ///      signature (including malleated/non-canonical signatures and
    ///      random 65-byte blobs, both of which `ECDSA.recover` would revert
    ///      on but `ECDSA.tryRecover` reports as an error instead), not an
    ///      over-budget `maxCost`, not a replayed nonce, and not
    ///      malformed/wrong-length `paymasterData` - all of these return
    ///      `SIG_VALIDATION_FAILED` packed into `validationData` instead,
    ///      because reverting during validation lets a bundler grief this
    ///      paymaster (or the account) out of the mempool, and a dummy
    ///      signature used for `eth_estimateUserOperationGas` gas estimation
    ///      must be able to hit this path without reverting. The one
    ///      exception is `validUntil == 0`, which reverts deliberately: it is
    ///      part of the signed voucher, so only our own trusted sponsor
    ///      signer can produce it, and EntryPoint treats 0 as "valid forever"
    ///      rather than "invalid" - better to fail loudly than silently grant
    ///      infinite validity to what was likely a signer-side bug.
    function _validatePaymasterUserOp(PackedUserOperation calldata userOp, bytes32 userOpHash, uint256 maxCost)
        internal
        override
        returns (bytes memory context, uint256 validationData)
    {
        (bool ok, SponsorshipVoucherData memory voucher) = _decodeVoucher(userOp.paymasterAndData);
        if (!ok) {
            return ("", _packValidationData(true, 0, 0));
        }

        bytes32 stableHash = hashStableFields(userOp);
        bytes32 digest = hashSponsorshipVoucher(
            stableHash,
            voucher.subjectHash,
            voucher.maxCostWei,
            voucher.validAfter,
            voucher.validUntil,
            voucher.voucherNonce
        );
        (address recovered, ECDSA.RecoverError err,) = ECDSA.tryRecover(digest, voucher.signature);

        if (err != ECDSA.RecoverError.NoError || recovered != sponsorSigner) {
            return ("", _packValidationData(true, voucher.validUntil, voucher.validAfter));
        }

        require(voucher.validUntil != 0, "NetizenVerifyingPaymaster: validUntil must be nonzero");

        if (maxCost > voucher.maxCostWei) {
            return ("", _packValidationData(true, voucher.validUntil, voucher.validAfter));
        }

        if (usedVoucherNonces[userOp.sender][voucher.voucherNonce]) {
            return ("", _packValidationData(true, voucher.validUntil, voucher.validAfter));
        }

        // Consumed HERE, during validation, not in postOp: EntryPoint validates
        // every userOp in a bundle before executing any of them, so a
        // postOp-only consume would let one voucher pay for two userOps that
        // land in the same bundle.
        usedVoucherNonces[userOp.sender][voucher.voucherNonce] = true;

        emit UserOpSponsored(
            userOp.sender, voucher.voucherNonce, userOpHash, voucher.subjectHash, voucher.maxCostWei, maxCost
        );

        return ("", _packValidationData(false, voucher.validUntil, voucher.validAfter));
    }
}
