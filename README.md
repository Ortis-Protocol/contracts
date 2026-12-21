# Ortis Protocol contracts

The onchain part of the Ortis Protocol: who is a member of a community, how it votes, which organisations and credentials it recognises, and how member accounts work. The specs are in [osps](https://github.com/Ortis-Protocol/osps), the libraries and node software in [protocol](https://github.com/Ortis-Protocol/protocol).

## What is here

| Folder | Toolchain | Contents |
|---|---|---|
| [`governor-contract/`](governor-contract) | Hardhat | Membership (`CitizenNFT`, `AttesterNFT`, v2 and v3), governance (`MaciAttesterGovernor`), and the registries (`CommunityRegistry`, `OrgRegistry`, `CredentialRegistry`), with deploy scripts and deployment records |
| [`passkey-accounts/`](passkey-accounts) | Foundry | Fork tests for member accounts: a Safe owned by a passkey or a 12-word key, with social recovery and session keys. No contracts of its own; it tests the deployed Safe modules together |
| [`paymaster/`](paymaster) | Foundry | `NetizenVerifyingPaymaster`, an ERC-4337 paymaster that sponsors member transactions against signed vouchers |

## Live deployment

The first community, Röbel/Müritz, runs on Gnosis (chain id 100).

| Contract | Address |
|---|---|
| CitizenNFTv2 | `0x59aA26f499D7C2B3EC2c8524Ed06F54fc4E85dE5` |
| AttesterNFTv2 | `0xC587F383696D3c9DF7A6eE03A9160E40Ae1cdb82` |
| MaciAttesterGovernor | `0x5F5e499Dc1872c2Ce19a4b50cd10f680e78E3Ba3` |
| Timelock | `0x5b358A77E89FF3d699607b4fC235b381d67f3d05` |
| CommunityRegistry | `0x1c4B243a5f72248aEFcd6F11caf0d3cFAe9fF889` |
| OrgRegistry | `0x320b4ea2f4E31b81245e684D08AF593DE05E9919` |
| CredentialRegistry | `0xF06BAa9396ef57E660D3549897d5ca8fb788b8E1` |
| NetizenVerifyingPaymaster | `0x11ed03Db610c88b010FfE38B13142D3657f2E84f` |

This table is a convenience. The records under [`governor-contract/deployments/`](governor-contract/deployments) and [`paymaster/deployments/`](paymaster/deployments) are the source of truth, and they also list the archived Base deployment.

## Run the tests

```bash
cd governor-contract
npm install
npx hardhat test
```

The two Foundry folders need `forge` and their dependencies under `lib/`; each folder's README says which.

## Things to know

- Each folder is a separate project with its own dependencies. There is no shared workspace yet.
- Deployed sources must not be edited, comments included: several are verified byte for byte against the chain. A change means a new version in a new file.
- The folder name `governor-contract` and the word "Netizen" in some contract names are historical. Renaming a deployed contract's source would break its verification.
- `CommunityRegistry` has no owner and no admin. A community's record can only be changed by that community's own timelock or Safe.

## Licence

There is no single licence for this repository. Every Solidity file states its own in its `SPDX-License-Identifier` line: MIT for the membership and governance contracts, AGPL-3.0-only for the registries and the passkey tests, GPL-3.0 for the paymaster (it builds on eth-infinitism's account-abstraction contracts).
