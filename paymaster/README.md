# contracts

Foundry workspace for the Netizen paymaster stack. Currently ships one
contract: `NetizenVerifyingPaymaster`, an ERC-4337 (EntryPoint v0.7) verifying
paymaster that sponsors userOps against off-chain-issued, EIP-712-signed
vouchers.

## What it does

A trusted off-chain sponsor (the Netizen node) signs a `SponsorshipVoucher`
committing to pay for one specific userOp, up to a fixed budget, within a
validity window. `NetizenVerifyingPaymaster.validatePaymasterUserOp` checks
that signature during EntryPoint's validation phase and burns the voucher's
nonce so it cannot be redeemed twice - including twice inside the same
bundle (see "Why the nonce is consumed during validation" below).

It never reverts on any attacker-reachable input: not a bad signature
(including malleated/non-canonical signatures and arbitrary 65-byte blobs -
`ECDSA.tryRecover` reports these as an error rather than throwing, unlike
`ECDSA.recover`), not an over-budget `maxCost`, not a replayed nonce, and not
malformed or wrong-length `paymasterData`. All of these return
`SIG_VALIDATION_FAILED` packed into `validationData` instead. Reverting
during validation lets a bundler grief the paymaster (or the account) out of
the mempool, and a dummy signature used for `eth_estimateUserOperationGas`
gas estimation must be able to hit this path without reverting. The one
deliberate exception is `validUntil == 0`, which reverts: it can only be
produced by our own trusted sponsor signer (tampering it breaks the
signature check first), and EntryPoint treats `0` as "valid forever" rather
than "invalid" - failing loudly beats silently granting infinite validity to
what was likely a signer-side bug.

## `paymasterData` layout

Everything after the fixed 52-byte EntryPoint v0.7 header of
`paymasterAndData` (`verifyingContract` (20 bytes) ++
`paymasterVerificationGasLimit` (16 bytes) ++ `paymasterPostOpGasLimit` (16
bytes)):

```solidity
abi.encode(
  uint48  validAfter,
  uint48  validUntil,
  bytes32 voucherNonce,
  bytes32 subjectHash,
  uint256 maxCostWei,
  bytes   signature      // 65-byte ECDSA over the EIP-712 digest
)
```

A well-formed `paymasterData` (with a 65-byte signature) is always exactly
**320 bytes**. The contract checks that length up front and treats anything
else as an unparseable voucher (`SIG_VALIDATION_FAILED`, not a revert) -
it does not call `abi.decode` on this tail at all, since `abi.decode` would
revert on internally-inconsistent offset/length words even when the outer
length happens to be exactly right. The five fixed-size head fields are
read via `calldataload` at their known offsets, and the signature is sliced
from its known fixed offset (224:289) directly, regardless of what the
tail's own internal length word claims.

## What gets signed

The signature does **not** cover EntryPoint's own `userOpHash`: that hash
includes `paymasterAndData` in full, which contains the signature itself -
signing it would be circular. Instead the voucher signs
`hashStableFields(userOp)`, a public view helper on the contract:

```
hashStableFields(userOp) = keccak256(abi.encode(
  sender, nonce, keccak256(initCode), keccak256(callData),
  accountGasLimits, preVerificationGas, gasFees,
  paymasterVerificationGasLimit, paymasterPostOpGasLimit
))
```

This is every userOp field except the userOp's own `signature` and the
`paymasterData` tail. It is exposed publicly precisely so the TypeScript
signer (paymaster-sdk, a later task) can be tested against byte-identical
output - see `test/fixtures/voucher-vector.json`, the golden vector both
languages must reproduce.

That hash becomes the `userOpHash` field of the EIP-712 struct:

```solidity
SponsorshipVoucher(
  bytes32 userOpHash,   // hashStableFields(userOp) above, NOT EntryPoint's userOpHash
  bytes32 subjectHash,
  uint256 maxCostWei,
  uint48  validAfter,
  uint48  validUntil,
  bytes32 nonce
)
```

signed over the EIP-712 domain:

```
{ name: "NetizenSponsorship", version: "2", chainId, verifyingContract: address(this) }
```

`hashSponsorshipVoucher(...)` is also exposed publicly, so a caller with the
`hashStableFields` output plus the other voucher fields can reproduce the
exact digest that gets signed/verified without reimplementing EIP-712
domain-separator math.

## Why the nonce is consumed during validation, not `postOp`

`usedVoucherNonces` is `mapping(address sender => mapping(bytes32 nonce =>
bool))`, written from inside `validatePaymasterUserOp` itself. EntryPoint
validates every userOp in a bundle before executing any of them. A
postOp-only consume would let the same voucher pay for two userOps that land
in the same bundle - the first op's postOp hasn't run yet when the second
op's validation happens, so a nonce that is only marked "used" in postOp
would still look unused to the second op's validation call. Consuming it
during validation closes that window.

Legality of this write comes entirely from the paymaster being a **staked**
ERC-7562 entity (see "Deployment precondition" below) - a staked entity may
freely read/write its own contract's storage during validation, full stop.
Keying the mapping by `sender` first does **not** contribute to that
legality - `usedVoucherNonces` is a double mapping (`sender => nonce =>
bool`), and ERC-7562's narrower allowance for *unstaked* entities only
covers single-level `mapping(address => value)` slots, not a nested one like
this. What sender-first keying actually buys: two different members can
reuse the same `voucherNonce` value without colliding, since each sender
gets its own nonce namespace (test: "same nonce, different sender is
independent"). Don't read the key structure as a substitute for staking.

## Deployment precondition: this paymaster MUST be staked

Because `validatePaymasterUserOp` writes storage (`usedVoucherNonces`)
during validation, ERC-7562 bundlers require this paymaster to carry stake
with the EntryPoint (`addStake`, inherited from `BasePaymaster`) before they
will accept userOps that use it. **This is not a suggestion** - deploy
unstaked and ERC-7562-conformant bundlers will drop every userOp that uses
this paymaster, or at best rate-limit to one op per sender in the mempool.

Deploy flow:

```solidity
NetizenVerifyingPaymaster paymaster = new NetizenVerifyingPaymaster(entryPoint, sponsorSigner);
paymaster.addStake{value: STAKE_AMOUNT}(UNSTAKE_DELAY_SEC); // owner-only, inherited from BasePaymaster
paymaster.deposit{value: GAS_FLOAT_AMOUNT}();                // funds the actual gas the paymaster fronts
```

`entryPoint` must be the canonical EntryPoint v0.7 address
(`0x0000000071727De22E5E9d8BAf0edAc6f37da032`) on whichever chain this is
deployed to. `sponsorSigner` is the address whose EIP-712 signature is
trusted; it can be rotated later by the owner via `setSponsorSigner`.

**The owner is a full custodian, not just a signer-rotation key.**
`deposit()` is open to anyone (so third parties can top up the paymaster's
EntryPoint balance), but `withdrawTo`, `withdrawStake`, and `unlockStake`
(all inherited from `BasePaymaster`) are `onlyOwner` - meaning the owner can
withdraw funds that third parties deposited, not just funds it staked
itself. Do not deploy with an EOA as owner in production: use a Safe
(multisig) or a timelock as the constructor's implicit owner
(`Ownable(msg.sender)` via `BasePaymaster` - deploy from that Safe/timelock,
or `transferOwnership` to it immediately after deployment).

## License: GPL-3.0

This contract is GPL-3.0, and there was no permissively-licensed path
available - verified against the actual SPDX headers in
`lib/account-abstraction/contracts/**/*.sol`, not assumed:

- `core/BasePaymaster.sol` - `GPL-3.0`
- `interfaces/IPaymaster.sol` - `GPL-3.0`
- `interfaces/PackedUserOperation.sol` - `GPL-3.0`
- `core/UserOperationLib.sol`, `core/Helpers.sol` - `GPL-3.0`
- `interfaces/IStakeManager.sol`, `core/StakeManager.sol` - `GPL-3.0-only`

The brief's fallback plan was "implement `IPaymaster` directly instead of
inheriting `BasePaymaster`" to keep a permissive license. That does not
work here: `IPaymaster.sol` and `PackedUserOperation.sol` - which any
ERC-4337 paymaster must import just to speak the paymaster ABI at all - are
themselves `GPL-3.0`. There is no way to implement this contract's interface
without pulling in GPL-3.0 code, regardless of which base is chosen. Given
that, we took the path that also gives us `deposit`/`addStake`/`withdrawTo`/
`unlockStake`/`withdrawStake` and the EntryPoint-only guard
(`_requireFromEntryPoint`) for free: inheriting `BasePaymaster`.

OpenZeppelin's `EIP712`, `ECDSA`, `Ownable`, and `MessageHashUtils` (all
MIT) are also used; they do not change the outcome since GPL-3.0 already
applies via `BasePaymaster`.

## Cross-language golden vector

`test/fixtures/voucher-vector.json` is one complete, self-describing worked
example: fixed userOp fields, the `hashStableFields` output, the EIP-712
digest, a fixed private key (Anvil/Hardhat's well-known test account #0)
and its signature, the `paymasterData` tail, and the full, ready-to-submit
`paymasterAndData` (the tail concatenated behind `verifyingContract` and the
two packed gas limits - 372 bytes). All numeric fields that could exceed
2^53 are encoded as decimal **strings**, not JSON numbers, so parsing in
TypeScript cannot silently lose precision.

`domain.verifyingContract` and `entryPoint` are both CREATE addresses pinned
to a fixed synthetic deployer (`address(0xBEEF)`) at fixed nonces - not a
real deployment, just reproducible constants so the vector doesn't depend on
any particular chain state. `test/NetizenVerifyingPaymaster.t.sol`'s
`test_goldenVectorDigestAndSignature` reproduces that exact deployment
sequence and asserts: both addresses match the fixture; the recorded
`paymasterAndData` is exactly `verifyingContract ++ paymasterVerificationGasLimit
++ paymasterPostOpGasLimit ++ paymasterData` (so the JSON's pieces and its
"complete" field can't silently drift apart); the contract's
`hashStableFields` and EIP-712 digest match the recorded values; the
recorded signature recovers to the recorded signer and re-signing the digest
with the recorded private key reproduces the recorded signature bytes
exactly; and `validatePaymasterUserOp`, called with the recorded
`paymasterAndData` unmodified, accepts it. The TypeScript signer (a later
task) is expected to reproduce the same `hashStableFields`, `eip712Digest`,
and `paymasterAndData` bytes from the same inputs - this file is the only
thing keeping the two languages in agreement.

## Foundry

Forge / Cast / Anvil toolkit. See https://book.getfoundry.sh/.

```shell
export PATH="$HOME/.foundry/bin:$PATH"

forge build            # compile
forge test -vv         # run the test suite
forge fmt              # format
forge build --sizes    # confirm contracts fit the 24,576-byte limit
```

Dependencies (`lib/`) are installed via `forge install`, pinned in
`foundry.toml`'s `remappings`, and are gitignored - not vendored into this
repo. Run `forge install` (or re-run the original `forge install
eth-infinitism/account-abstraction@v0.7.0 --no-git` /
`forge install OpenZeppelin/openzeppelin-contracts --no-git` /
`forge install foundry-rs/forge-std --no-git` commands) if `lib/` is empty.

The Kernel E2E test (`test/KernelAccountE2E.t.sol`) additionally needs the
Kernel v3.1 stack, PINNED to the exact versions the live Gnosis/Base
deployments were built from (the v3.1 tag; its solady submodule commit;
its ExcessivelySafeCall commit). `forge install` cannot express "a
dependency's own submodule pin" cleanly, so install these three by hand:

```shell
cd contracts
git clone --depth 1 --branch v3.1 https://github.com/zerodevapp/kernel /tmp/kernel-v31
mkdir -p lib/kernel && cp -R /tmp/kernel-v31/src lib/kernel/src && cp /tmp/kernel-v31/LICENSE.txt lib/kernel/
rm -rf lib/kernel/src/mock lib/kernel/src/sdk   # not needed to compile the stack

git clone https://github.com/vectorized/solady /tmp/solady \
  && git -C /tmp/solady checkout 9deb9ed36a27261a8745db5b7cd7f4cdc3b1cd4e
mkdir -p lib/solady/src/utils && cp /tmp/solady/LICENSE.txt lib/solady/ \
  && for f in ECDSA EIP712 LibClone MerkleProofLib; do cp /tmp/solady/src/utils/$f.sol lib/solady/src/utils/; done

mkdir -p lib/ExcessivelySafeCall/src && curl -sL -o lib/ExcessivelySafeCall/src/ExcessivelySafeCall.sol \
  https://raw.githubusercontent.com/nomad-xyz/ExcessivelySafeCall/81cd99ce3e69117d665d7601c330ea03b97acce0/src/ExcessivelySafeCall.sol
```

SPDX reality of these imports (the standing licence rule: read the headers,
record what they force): Kernel v3.1 is MIT (`LICENSE.txt` exists at the
tag — pin tags, the post-v4 `dev` branch ships no licence file); solady is
MIT; ExcessivelySafeCall is `MIT OR Apache-2.0` (SPDX header only, the
pinned commit ships no licence file). None of them constrains
`NetizenVerifyingPaymaster`'s GPL-3.0, which remains forced by
account-abstraction's own GPL headers as documented above.

## Deploying the paymaster (per chain)

`script/DeployPaymaster.s.sol` deploys, STAKES (a hard ERC-7562
precondition, not a nicety), funds, and hands ownership to a Safe/Timelock
in one broadcast — it refuses to leave the deployer EOA as owner, because
the owner is a full custodian of the deposit. `script/TopUpPaymaster.s.sol`
tops up the gas deposit later (ownerless on purpose — `deposit()` is open).

```shell
ENTRYPOINT=0x0000000071727De22E5E9d8BAf0edAc6f37da032 \
SPONSOR_SIGNER=<address of $SIGNER_SPONSOR_KEY — UNFUNDED, never holds money> \
PAYMASTER_OWNER=<community Safe or Timelock> \
STAKE_WEI=1000000000000000000 UNSTAKE_DELAY_SEC=86400 DEPOSIT_WEI=5000000000000000000 \
forge script script/DeployPaymaster.s.sol --rpc-url "$RPC_URL" --broadcast --private-key "$DEPLOYER_KEY"
```

Then put the printed address into the manifest's
`identity.authBridge.paymaster["<chainId>"]`, re-run `netizen render`, and
restart the signer. `preVerificationGas` estimation with the 372-byte stub
(see `@netizen-labs/accounts`' `stubPaymasterAndData`) happens client-side
in the SDK BEFORE `/v1/sponsor` — re-estimating after sponsorship
invalidates the voucher.
