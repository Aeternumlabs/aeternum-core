# Aeternum Core

[![Lint](https://github.com/Aeternumlabs/aeternum-core/actions/workflows/lint.yml/badge.svg)](https://github.com/Aeternumlabs/aeternum-core/actions/workflows/lint.yml) 
[![Tests](https://github.com/Aeternumlabs/aeternum-core/actions/workflows/test.yml/badge.svg)](https://github.com/Aeternumlabs/aeternum-core/actions/workflows/test.yml)
[![Slither](https://github.com/Aeternumlabs/aeternum-core/actions/workflows/slither.yml/badge.svg)](https://github.com/Aeternumlabs/aeternum-core/actions/workflows/slither.yml)
[![License: BUSL 1.1](https://img.shields.io/badge/License-BUSL--1.1-blue.svg)](https://github.com/Aeternumlabs/aeternum-core/blob/main/LICENSE.md)

A trustless, non-custodial asset recovery & inheritance protocol on Ethereum assets.

Aeternum Core lets users store ETH in a self-sovereign vault, send and receive funds like a normal wallet, and configure a backup address with an inactivity timer. If the user goes silent beyond their chosen period — lost keys, death, incapacitation — the protocol automatically transfers their ETH to the backup address. No custodians. No admin backdoors. Just code.

## Table of Contents

- [Documentation](https://www.aeternumvault.xyz/docs/)
- [Architecture](#architecture)
- [Repository Structure](#repository-structure)
- [Trust Model](#trust-model)
- [How It Works](#how-it-works)
- [Immutable Variables](#immutable-variables)
- [Dependencies](#dependencies)
- [Quickstart](#quickstart)
- [Development](#development)
- [Post-Deployment](#post-deployment)
- [Security](#security)
- [Audit](#audit)
- [License](#license)

## Architecture

Aeternum Core is a single-contract architecture. Each registered wallet has its own isolated vault within the contract — balances are tracked individually, never pooled. Recovery is triggered via a permissionless `triggerRecovery(wallet)` function: any external address may call it once a wallet's inactivity period has elapsed, and the contract independently re-validates all safety conditions regardless of who calls it.

In practice, recovery is automated by the Aeternum Labs keeper bot, with Gelato and Chainlink CRE planned as additional independent keepers in later phases. None of this requires a contract change — every keeper, present or future, is just another permissionless caller of `triggerRecovery`. For the full keeper architecture — off-chain discovery, on-chain validation, batched execution, and the multi-chain rollout — see the [Keeper Network documentation](https://www.aeternumvault.xyz/docs/architecture/keeper-network).

```
AeternumVault
├── User Vault (per address)
│   ├── balance                                 ← ETH held in escrow
│   ├── backupAddress                           ← recovery destination
│   ├── inactivityPeriod                        ← seconds before recovery triggers
│   └── lastActivity                            ← timestamp of last on-chain interaction
│
└── Keeper Interface (permissionless)
    ├── triggerRecovery(wallet)                 ← permissionless recovery entry point
    ├── isRecoveryDue(wallet)                   ← free view; used by the Aeternum Labs bot to
    │                                             re-validate DB candidates before submission
    └── getTriggerableVaultsBatch(start, size)  ← permissionless batch view for querying due
                                                  wallets directly from chain state; not used
                                                  by the Aeternum Labs bot's live scan path,
                                                  which relies on its own indexed database
                                                  instead. Available to any other keeper,
                                                  researcher, or tool that wants to query due
                                                  wallets without running its own indexer.
```

## Repository Structure

```
aeternum-core/
├── src/
│   ├── AeternumVault.sol                          ← Core contract
│   └── interfaces/
│       └── IAeternumVault.sol                     ← Full interface (events, errors, structs, functions)
│
├── test/
│   ├── unit/
│   │   └── AeternumVault.t.sol                    ← Unit, fuzz, and invariant tests
│   ├── invariant/
│   │   └── AeternumVaultEchidna.sol               ← Echidna property-based fuzzing suite
│   └── mocks/
│       ├── ReentrantAttacker.sol                  ← Reentrancy security test helper
│       ├── RejectingReceiver.sol                  ← Failed recovery simulation helper
│       ├── RejectingCallerMock.sol                ← Transfer failure simulation (withdrawAll/cancel)
│       └── ToggleableReceiver.sol                 ← Backup that rejects ETH until switched off (retry and blacklist tests)
│
├── script/
│   ├── Deploy.s.sol                               ← Deployment script with post-deploy checks
│   └── HelperConfig.s.sol                         ← Network-aware configuration resolver
│
├── audits/
│   ├── 2026-07-07_Aeternum-core_audit_rev3.pdf    ← Security audit — Revision 3 (current, keeper architecture)
│   ├── 2026-06-03_Aeternum-core_audit_rev2.pdf    ← Security audit — Revision 2 (fee-free model)
│   └── 2026-05-04_Aeternum-core_audit_rev1.pdf    ← Security audit — Revision 1 (original pre-audit)
│
├── lib/
│   ├── forge-std                                  ← Foundry standard library
│   └── openzeppelin-contracts                     ← OpenZeppelin contracts
│
├── echidna.config.yml                             ← Echidna fuzzer configuration
├── foundry.lock                                   ← Foundry dependency lockfile
├── foundry.toml                                   ← Foundry configuration
├── .solhint.json                                  ← Solhint linting rules
├── .env.example                                   ← Environment variable template
├── README.md                                      ← Project overview and documentation
├── CONTRIBUTING.md                                ← Contribution guidelines
├── LICENSE.md                                     ← License (BUSL 1.1)
└── SECURITY.md                                    ← Security policy and vulnerability disclosure
```

## Trust Model

| Actor | Can Do | Cannot Do |
|---|---|---|
| **User** | Register, deposit, send, withdrawAll, ping, update config, cancel | Access other users' funds |
| **Any external caller** (Aeternum Labs' keeper bot, a future Gelato/CRE keeper, the beneficiary, or any other address) | Call `triggerRecovery(wallet)` once inactivity conditions are met; call `getTriggerableVaultsBatch` (view) | Alter configs, redirect funds, or trigger recovery before the inactivity period elapses |
| **No one** | — | Pause recovery, upgrade the contract, or access user funds |

## How It Works

**1. Register**

The user calls `register()` with a backup address and inactivity period. ETH deposited at registration goes directly into their vault.

**2. Use the vault**

The vault behaves like a normal wallet. Users can `deposit()` ETH, `send()` ETH to any address, `withdrawAll()` back to themselves, and update their recovery configuration at any time. Every interaction resets the inactivity timer and the failed-recovery counter — proving liveness to the contract.

**3. Stay active**

If a user wants to prove liveness without moving funds, they call `ping()` — a single cheap storage write that resets the timer.

**4. Recovery triggers**

When a wallet's inactivity period has elapsed and its balance is non-zero, any external caller may call `triggerRecovery(wallet)` to transfer the escrowed ETH to the registered backup address. The contract validates all conditions independently of the caller — the caller supplies only a wallet address and has no influence over the outcome. In practice, this is automated by the Aeternum Labs keeper bot in the current phase; see [Keeper Network](https://www.aeternumvault.xyz/docs/architecture/keeper-network) for how it discovers, validates, and submits due wallets.

**5. Failed recovery**

If a backup address cannot receive ETH (e.g. a contract that rejects transfers), the failure is counted. While the vault is active, any owner activity (`ping`, `deposit`, `send`, `withdrawAll`, or a config update) resets the count, so only consecutive failures with no owner activity in between add up. After `MAX_RECOVERY_ATTEMPTS` consecutive failures the vault is abandoned: it is no longer monitored, and the failing backup address is blocked for every user.

The balance of an abandoned vault stays fully accessible — the owner can still `send()`, `withdrawAll()` or `cancelRecovery()` at any time. `deposit()`, `ping()` and config updates revert with `WalletAbandoned`, because they cannot restore monitoring. To resume protection, the owner calls `register()` with a new backup address; any balance left in the vault is carried forward.

**6. Cancel anytime**

Users can call `cancelRecovery()` at any time — including after abandonment — to withdraw their full balance and deregister from monitoring in a single transaction.

## Immutable Variables

| Immutable Variable | Value | Description |
|---|---|---|
| `MIN_INACTIVITY_PERIOD` | 180 days (5 minutes for testnet) | Minimum inactivity period users are allowed to configure |
| `MAX_INACTIVITY_PERIOD` | 3650 days | Maximum allowed inactivity period to prevent permanent fund lockup |
| `MAX_RECOVERY_ATTEMPTS` | 3 | Consecutive failed recovery attempts (with no owner activity in between) before a vault is abandoned |

## Dependencies

### Required

- **[Foundry](https://book.getfoundry.sh/getting-started/installation)** — Development framework

```bash
  curl -L https://foundry.paradigm.xyz | bash
  foundryup
```

- **[OpenZeppelin Contracts](https://github.com/OpenZeppelin/openzeppelin-contracts)** — ReentrancyGuard

```bash
  forge install OpenZeppelin/openzeppelin-contracts --no-commit
```

### Optional

- **[Slither](https://github.com/crytic/slither)** — Static analysis

```bash
  pip install slither-analyzer --break-system-packages
```

- **[Echidna](https://github.com/crytic/echidna)** — Property-based fuzz testing

```bash
  docker pull ghcr.io/crytic/echidna/echidna
```

- **[Solhint](https://github.com/protofire/solhint)** — Linting

```bash
  npm install -g solhint
```

- **[lcov](https://github.com/linux-test-project/lcov)** — Coverage reports

```bash
  # Ubuntu
  sudo apt install lcov

  # macOS
  brew install lcov
```

## Quickstart

### 1. Clone the repository

```bash
git clone https://github.com/Aeternumlabs/aeternum-core.git
cd aeternum-core
```

### 2. Install dependencies

```bash
git submodule update --init --recursive
```

### 3. Set environment variables

```bash
cp .env.example .env
```

### 4. Build contracts

```bash
forge build
```

## Development

### Testing

```bash
# Full test suite
forge test -vv

# With gas report
forge test --gas-report

# Specific test
forge test --match-test <test_name> -vvvv

# Fuzz tests only
forge test --match-test testFuzz -vv

# Invariant tests only
forge test --match-test invariant -vv
```

### Coverage

```bash
forge coverage
```

### Static Analysis

```bash
# Slither
slither src/AeternumVault.sol \
  --solc-remaps "@openzeppelin/contracts/=lib/openzeppelin-contracts/contracts/"

# Solhint
solhint src/AeternumVault.sol
```

### Property-Based Fuzz Testing

```bash
# Create Echidna alias
alias echidna='docker run --rm -v $(pwd):/src -w /src ghcr.io/crytic/echidna/echidna echidna'
source ~/.bashrc

# Run property-based fuzzing
echidna test/invariant/AeternumVaultEchidna.sol \
  --contract AeternumVaultEchidna \
  --config echidna.config.yml
```

The harness acts through three actor contracts that it deploys and funds itself, so `balanceContract` (funds the harness) and `maxTimeDelay` (at least `MIN_INACTIVITY_PERIOD`, 180 days) in `echidna.config.yml` must stay set. Without them no vault call has ETH to send and recovery is rarely due.

### Deployment

```bash
# Import your private key into Foundry's local keystore
cast wallet import private-key --interactive

# Dry run — Sepolia
forge script script/Deploy.s.sol \
  --rpc-url $SEPOLIA_RPC_URL \
  -vvvv

# Live deploy + Etherscan verification — Sepolia
forge script script/Deploy.s.sol \
  --account private-key \
  --rpc-url $SEPOLIA_RPC_URL \
  --etherscan-api-key $ETHERSCAN_API_KEY \
  --broadcast \
  --verify \
  -vvvv

# Dry run — Mainnet (always run before broadcasting)
forge script script/Deploy.s.sol \
  --rpc-url $MAINNET_RPC_URL \
  -vvvv

# Live deploy + Etherscan verification — Mainnet
forge script script/Deploy.s.sol \
  --account private-key \
  --rpc-url $MAINNET_RPC_URL \
  --etherscan-api-key $ETHERSCAN_API_KEY \
  --broadcast \
  --verify \
  -vvvv
```

## Post-Deployment

After deploying the contract:

1. Copy the deployed contract address into `.env` as `CONTRACT_ADDRESS`.
2. Set `NEXT_PUBLIC_SEPOLIA_CONTRACT_ADDRESS` in the frontend `.env`.
3. Update the Ponder indexer start block and contract address in `ponder.config.ts`.
4. Start the keeper bot, pointing it at the deployed contract address and the running Ponder instance. The bot begins monitoring immediately — no on-chain registration required.
5. Verify end-to-end: register a test vault with the minimum inactivity period, wait for expiry, and confirm the keeper bot submits `triggerRecovery` and the ETH reaches the backup address.

## Security

### Design Principles

- **Checks-Effects-Interactions (CEI)** enforced on all ETH-transferring paths
- **ReentrancyGuard** applied as a secondary defence layer on every function that receives or sends ETH (`register`, `deposit`, `withdrawAll`, `send`, `cancelRecovery`, `triggerRecovery`). `ping` and the two config updates move no ETH and only touch the caller's own configuration
- **No admin backdoors** — the contract contains no owner or privileged roles capable of pausing recovery, redirecting funds, or accessing user balances
- **Permissionless entry point safety** — `triggerRecovery(wallet)` delegates entirely to `_executeRecovery`, which re-validates all conditions from storage before acting. The caller supplies only a wallet address — they cannot redirect funds, force early recovery, or cause double-spend regardless of who they are
- **O(1) registry removal** — swap-and-pop with 1-indexed mappings prevents array corruption across any sequence of removals, whether from separate transactions, multiple `triggerRecovery` calls batched into a single transaction, or several keepers acting independently
- **Failed recovery handling** — after `MAX_RECOVERY_ATTEMPTS` consecutive failures (with no owner activity in between), the vault is abandoned and the failing backup address is permanently blocked. The balance remains self-claimable via `withdrawAll()`, `send()` or `cancelRecovery()`; deposits, pings and config updates revert on an abandoned vault, and `register()` with a new backup address restores monitoring
- **Direct ETH transfer rejection** — `receive()` explicitly reverts, preventing accidental ETH loss

### Known Considerations

- `block.timestamp` is used for inactivity comparisons. Validator manipulation is bounded to ~12 seconds — negligible for inactivity periods measured in days and months.
- The external ETH transfer in `_executeRecovery` is acknowledged (Slither: reentrancy-eth). Exploitation is prevented by `nonReentrant` on `triggerRecovery`, balance zeroing before the call (CEI), and abandonment after `MAX_RECOVERY_ATTEMPTS` consecutive failures — eliminating the retry loop entirely.

### Updates

- **December 2026 — Recovery State and Failure Counter Fixes.** Addressed two externally reported issues affecting abandoned vaults and recovery retry handling. Abandoned vaults could previously accept owner operations without being reactivated or returned to the keeper registry, potentially leaving funds unrecoverable. Additionally, failed recovery attempts could persist across successful owner activity, resulting in premature abandonment and backup-address blacklisting. 

  The fixes enforce active-wallet checks on owner operations and reset the failed recovery counter following successful owner activity. Re-registration after abandonment still initializes a fresh recovery configuration while preserving the vault's remaining balance.

  Added regression tests and expanded Echidna invariant coverage. All 13 properties passed across a 50,000-call fuzzing campaign.

## Audit

### Internal Audit Reports

- [Revision 3 — 7th July 2026](audits/2026-07-07_Aeternum-core_audit_rev3.pdf) — current. Reflects the migration from Chainlink Automation to the permissionless keeper architecture.
- [Revision 2 — 3rd June 2026](audits/2026-06-03_Aeternum-core_audit_rev2.pdf) — fee-free model migration.
- [Revision 1 — 4th May 2026](audits/2026-05-04_Aeternum-core_audit_rev1.pdf) — original pre-audit.

### External Audit Report

> Pending — targeting external audit engagement prior to mainnet deployment.

### Bug Bounty

> Details to be announced soon.

## License

AeternumVault V1 is source-available and licensed under the Business Source License 1.1 (BUSL-1.1). The protocol will automatically transition to GNU General Public License, version 3.0 or later, the earlier of (a) four years from the date of the first production deployment of the Licensed Work on the Ethereum Mainnet, or (b) January 1, 2031.
