# RailGuard

A Clarity smart contract deployed on the Stacks blockchain that profiles payment-processor reliability by tracking settlement speed, failure rates, and chargeback-handling efficiency. Each registered processor accumulates an on-chain reliability score expressed in basis points (0–10,000) that is recalculated automatically after every transaction record or dispute update.

---

## Table of Contents

- [Features](#features)
- [Architecture Overview](#architecture-overview)
- [Scoring Model](#scoring-model)
- [Error Codes](#error-codes)
- [Contract Functions](#contract-functions)
  - [Admin Functions](#admin-functions)
  - [Processor Management](#processor-management)
  - [Transaction Record Submission](#transaction-record-submission)
  - [Chargeback Reporting and Dispute Resolution](#chargeback-reporting-and-dispute-resolution)
  - [Read-Only Functions](#read-only-functions)
- [Constants and Status Codes](#constants-and-status-codes)
- [Installation](#installation)
- [Deployment](#deployment)
- [Usage Examples](#usage-examples)
- [License](#license)

---

## Features

- **Processor Registry** — Any principal can register a payment-processor profile identified by an auto-incremented ID, with a reverse lookup by owner address.
- **Trusted Reporter System** — Only contract-owner-approved reporters may submit transaction records, preventing arbitrary data pollution.
- **Transaction Record Tracking** — Records capture amount, status (pending, settled, failed, chargeback), and settlement speed in Stacks blocks.
- **Settlement Speed Tiering** — Settlements are classified as fast (up to ~1 day / 144 blocks), medium (up to ~3 days / 432 blocks), or slow (up to ~7 days / 1,008 blocks).
- **Chargeback Dispute Lifecycle** — Reporters can open, resolve, or escalate chargeback disputes. Resolution speed is tracked per processor.
- **Automated Reliability Scoring** — A weighted formula recalculates a 0–10,000 basis-point reliability score on every mutating action.
- **Processor Comparison** — A read-only function directly compares two processors by score, returning which one ranks higher.
- **Comprehensive Scorecards** — A single `get-scorecard` call returns a full performance summary for any processor.

---

## Architecture Overview

```
CONTRACT-OWNER
    |
    +-- manages --> reporters (map)
                        |
                        +-- submit --> transaction-records (map)
                        |                   |
                        |                   +-- triggers --> processors (map)
                        |                                       (aggregate counters + score)
                        +-- report --> disputes (map)
                                          |
                                          +-- resolve/escalate --> processors (map)
                                                                    (chargeback metrics + score)
```

The contract maintains four primary data maps — `reporters`, `processors`, `transaction-records`, and `disputes` — plus three monotonically increasing ID counters (`next-processor-id`, `next-record-id`, `next-dispute-id`).

---

## Scoring Model

The reliability score is a weighted sum of four components, all expressed in basis points (bp) out of a maximum of 10,000.

| Component | Weight | Formula |
|---|---|---|
| Settlement success rate | 50% (5,000 bp) | `(settled-txs / total-txs) * 5000` |
| Fast settlement rate | 20% (2,000 bp) | `(fast-settlements / settled-txs) * 2000` |
| Low failure rate | 15% (1,500 bp) | `(1 - failure-rate) * 1500` |
| Chargeback resolution rate | 15% (1,500 bp) | `(chargebacks-resolved / chargeback-txs) * 1500` |

Notes:
- If `total-txs` is zero, the score is zero.
- If there are no chargebacks, the chargeback component grants the full 1,500 bp.
- The score is capped at 10,000.
- All division operations are safe — a zero denominator yields zero.

---

## Error Codes

| Constant | Code | Meaning |
|---|---|---|
| ERR-NOT-AUTHORIZED | u100 | Caller is not the contract owner or authorized party |
| ERR-PROCESSOR-NOT-FOUND | u101 | No processor exists with the given ID |
| ERR-PROCESSOR-EXISTS | u102 | Caller has already registered a processor |
| ERR-INVALID-SCORE | u103 | Score value is out of range |
| ERR-INVALID-AMOUNT | u104 | Transaction amount must be greater than zero |
| ERR-RECORD-NOT-FOUND | u105 | No transaction record exists with the given ID |
| ERR-INVALID-STATUS | u106 | Status or resolution code is not recognized |
| ERR-NOT-REPORTER | u107 | Caller is not an active reporter |
| ERR-REPORTER-EXISTS | u108 | Reporter is already registered |
| ERR-REPORTER-NOT-FOUND | u109 | No reporter entry found for the principal |
| ERR-ZERO-DENOMINATOR | u110 | Division by zero guard |
| ERR-DISPUTE-NOT-FOUND | u111 | No dispute record exists with the given ID |
| ERR-DISPUTE-CLOSED | u112 | Dispute has already been resolved or escalated |
| ERR-ALREADY-DISPUTED | u113 | The record already has an open or closed dispute |

---

## Contract Functions

### Admin Functions

#### `add-reporter`

```clarity
(define-public (add-reporter (reporter principal)))
```

**Parameters**
- `reporter` — The principal address to authorize as a trusted reporter.

**Purpose**
Grants a principal the ability to submit transaction records and manage disputes. Only the contract owner may call this function. Fails with `ERR-REPORTER-EXISTS` if the principal is already registered.

**Returns** `(ok true)` on success.

---

#### `remove-reporter`

```clarity
(define-public (remove-reporter (reporter principal)))
```

**Parameters**
- `reporter` — The principal address to deactivate.

**Purpose**
Sets the reporter's `active` flag to `false`, preventing future submissions. The reporter entry is retained for historical record-count queries. Only the contract owner may call this function.

**Returns** `(ok true)` on success.

---

### Processor Management

#### `register-processor`

```clarity
(define-public (register-processor (name (string-ascii 64))))
```

**Parameters**
- `name` — A human-readable name for the payment processor, up to 64 ASCII characters.

**Purpose**
Creates a new processor profile owned by `tx-sender`. Each principal may own at most one processor. Initializes all counters to zero and assigns an auto-incremented `processor-id`. Also writes a reverse-lookup entry in `processor-by-owner`.

**Returns** `(ok processor-id)` — the assigned numeric ID.

---

#### `deactivate-processor`

```clarity
(define-public (deactivate-processor (processor-id uint)))
```

**Parameters**
- `processor-id` — The numeric ID of the processor to deactivate.

**Purpose**
Sets the processor's `active` flag to `false`. May be called by either the processor's registered owner or the contract owner.

**Returns** `(ok true)` on success.

---

#### `reactivate-processor`

```clarity
(define-public (reactivate-processor (processor-id uint)))
```

**Parameters**
- `processor-id` — The numeric ID of the processor to reactivate.

**Purpose**
Restores a deactivated processor to active status. Only the contract owner may call this function.

**Returns** `(ok true)` on success.

---

### Transaction Record Submission

#### `submit-record`

```clarity
(define-public (submit-record
    (processor-id  uint)
    (amount        uint)
    (status        uint)
    (settle-blocks uint)))
```

**Parameters**
- `processor-id` — The target processor's numeric ID.
- `amount` — Transaction amount in the smallest unit (must be greater than zero).
- `status` — One of: `u0` (pending), `u1` (settled), `u2` (failed). Do not use `u3` (chargeback) directly — use `report-chargeback` instead.
- `settle-blocks` — Number of Stacks blocks elapsed from initiation to settlement. Pass `u0` for non-settled records.

**Purpose**
Records a single transaction against a processor's profile. Updates aggregate counters (total volume, settled/failed counts, settlement speed tier counters) and triggers an immediate reliability score recalculation. Increments the submitting reporter's `record-count`. Only active reporters may call this function.

**Returns** `(ok record-id)` — the assigned numeric record ID.

---

### Chargeback Reporting and Dispute Resolution

#### `report-chargeback`

```clarity
(define-public (report-chargeback (record-id uint)))
```

**Parameters**
- `record-id` — The ID of a previously submitted record with `status = u1` (settled).

**Purpose**
Opens a chargeback dispute against a settled transaction. Changes the record's status to `u3` (chargeback), creates a new dispute entry with `resolution = u0` (open), increments the processor's `chargeback-txs` counter, and decrements `settled-txs` by one. Triggers a score recalculation. Only active reporters may call this function.

**Returns** `(ok dispute-id)` — the assigned numeric dispute ID.

---

#### `resolve-dispute`

```clarity
(define-public (resolve-dispute (dispute-id uint) (resolution uint)))
```

**Parameters**
- `dispute-id` — The ID of an open dispute.
- `resolution` — One of: `u1` (resolved — processor handled the chargeback), `u2` (escalated — chargeback went unresolved).

**Purpose**
Closes an open chargeback dispute. Records the number of Stacks blocks taken to resolve the dispute and updates the processor's `chargebacks-resolved` or `chargebacks-escalated` counter accordingly. Recalculates `avg-chargeback-blocks` and triggers a score refresh. Only active reporters may call this function. Fails with `ERR-DISPUTE-CLOSED` if the dispute is not currently open.

**Returns** `(ok resolve-blocks)` — the number of blocks taken to close the dispute.

---

### Read-Only Functions

#### `get-processor`

```clarity
(define-read-only (get-processor (processor-id uint)))
```

**Purpose**
Returns the full data map entry for a processor, including all counters, speed tiers, chargeback metrics, and the current reliability score.

**Returns** `(ok processor-data)` or `ERR-PROCESSOR-NOT-FOUND`.

---

#### `get-processor-id-by-owner`

```clarity
(define-read-only (get-processor-id-by-owner (owner principal)))
```

**Purpose**
Reverse lookup: given an owner principal, returns the associated processor ID.

**Returns** `(ok processor-id)` or `ERR-PROCESSOR-NOT-FOUND`.

---

#### `get-reliability-score`

```clarity
(define-read-only (get-reliability-score (processor-id uint)))
```

**Purpose**
Returns only the reliability score (0–10,000 basis points) for a processor.

**Returns** `(ok score)` or `ERR-PROCESSOR-NOT-FOUND`.

---

#### `get-settlement-stats`

```clarity
(define-read-only (get-settlement-stats (processor-id uint)))
```

**Purpose**
Returns a breakdown of settlement performance: total settled, fast/medium/slow settlement counts, and the average settlement time in blocks.

**Returns**
```clarity
(ok {
  total-settled:      uint,
  fast-settlements:   uint,
  medium-settlements: uint,
  slow-settlements:   uint,
  avg-settle-blocks:  uint
})
```

---

#### `get-failure-rate`

```clarity
(define-read-only (get-failure-rate (processor-id uint)))
```

**Purpose**
Returns the processor's failure rate in basis points (0–10,000). A value of 500 represents a 5% failure rate.

**Returns** `(ok failure-rate-bps)` or `ERR-PROCESSOR-NOT-FOUND`.

---

#### `get-chargeback-stats`

```clarity
(define-read-only (get-chargeback-stats (processor-id uint)))
```

**Purpose**
Returns chargeback-specific metrics including total chargebacks, resolved and escalated counts, average resolution time in blocks, and the chargeback rate in basis points.

**Returns**
```clarity
(ok {
  total-chargebacks:     uint,
  chargebacks-resolved:  uint,
  chargebacks-escalated: uint,
  avg-resolution-blocks: uint,
  chargeback-rate-bps:   uint
})
```

---

#### `get-record`

```clarity
(define-read-only (get-record (record-id uint)))
```

**Purpose**
Returns the full data entry for a single transaction record, including its processor ID, reporter, amounts, status, settlement speed, and any linked dispute ID.

**Returns** `(ok record-data)` or `ERR-RECORD-NOT-FOUND`.

---

#### `get-dispute`

```clarity
(define-read-only (get-dispute (dispute-id uint)))
```

**Purpose**
Returns the full data entry for a dispute record including open/close block heights, resolution code, and the number of blocks taken to resolve it.

**Returns** `(ok dispute-data)` or `ERR-DISPUTE-NOT-FOUND`.

---

#### `get-reporter`

```clarity
(define-read-only (get-reporter (reporter principal)))
```

**Purpose**
Returns the reporter entry for a given principal, including active status, the block at which they were added, and their total record submission count.

**Returns** `(ok reporter-data)` or `ERR-REPORTER-NOT-FOUND`.

---

#### `is-active-reporter`

```clarity
(define-read-only (is-active-reporter (reporter principal)))
```

**Purpose**
Checks whether a given principal is currently an active reporter. Returns `false` rather than an error when the principal has no reporter entry at all.

**Returns** `(ok bool)`.

---

#### `compare-processors`

```clarity
(define-read-only (compare-processors (processor-a uint) (processor-b uint)))
```

**Parameters**
- `processor-a` — ID of the first processor.
- `processor-b` — ID of the second processor.

**Purpose**
Compares the reliability scores of two processors. Returns `u0` if scores are equal, `u1` if processor A scores higher, or `u2` if processor B scores higher. Missing processors are treated as having a score of zero.

**Returns** `(ok u0 | u1 | u2)`.

---

#### `get-scorecard`

```clarity
(define-read-only (get-scorecard (processor-id uint)))
```

**Purpose**
Returns a single consolidated performance summary for a processor, combining all key metrics into one response. Suitable for dashboards and integrations that need a single read.

**Returns**
```clarity
(ok {
  name:                (string-ascii 64),
  active:              bool,
  reliability-score:   uint,
  total-txs:           uint,
  total-volume:        uint,
  settled-txs:         uint,
  failed-txs:          uint,
  chargeback-txs:      uint,
  avg-settle-blocks:   uint,
  failure-rate-bps:    uint,
  chargeback-rate-bps: uint,
  score-updated-at:    uint
})
```

---

#### `get-contract-stats`

```clarity
(define-read-only (get-contract-stats))
```

**Purpose**
Returns global counters for the entire contract: total processors registered, total transaction records submitted, and total disputes opened.

**Returns**
```clarity
(ok {
  total-processors: uint,
  total-records:    uint,
  total-disputes:   uint
})
```

---

## Constants and Status Codes

### Transaction Status Codes

| Constant | Value | Meaning |
|---|---|---|
| STATUS-PENDING | u0 | Transaction is in progress |
| STATUS-SETTLED | u1 | Transaction completed successfully |
| STATUS-FAILED | u2 | Transaction failed |
| STATUS-CHARGEBACK | u3 | Transaction has been disputed as a chargeback |

### Dispute Resolution Codes

| Constant | Value | Meaning |
|---|---|---|
| DISPUTE-OPEN | u0 | Dispute is awaiting resolution |
| DISPUTE-RESOLVED | u1 | Processor handled the chargeback successfully |
| DISPUTE-ESCALATED | u2 | Chargeback went unresolved or was escalated |

### Settlement Speed Tiers

| Constant | Blocks | Approximate Duration |
|---|---|---|
| SPEED-TIER-FAST | u144 | ~1 day |
| SPEED-TIER-MEDIUM | u432 | ~3 days |
| SPEED-TIER-SLOW | u1008 | ~7 days |

Stacks produces approximately 144 blocks per day. Settlements at or below `SPEED-TIER-FAST` are classified as fast; above `SPEED-TIER-FAST` and at or below `SPEED-TIER-MEDIUM` are medium; all others are slow.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- [Node.js](https://nodejs.org/) v18 or later (for Clarinet's testing toolchain)
- Git

### Steps

1. Install Clarinet via the installer script or Homebrew:

```bash
# macOS / Linux via Homebrew
brew install clarinet

# Or via the official installer
curl -L https://install.clarinet.sh | sh
```

2. Verify the installation:

```bash
clarinet --version
```

3. Clone this repository:

```bash
git clone https://github.com/your-org/railguard.git
cd railguard
```

4. Check contract syntax:

```bash
clarinet check
```

5. Run the test suite:

```bash
clarinet test
```

---

## Deployment

### Local Devnet

Start a local Stacks devnet to test the full contract lifecycle before deploying to mainnet or testnet:

```bash
clarinet devnet start
```

The contract will be deployed automatically according to the `Clarinet.toml` manifest. The deploying address becomes `CONTRACT-OWNER`.

### Testnet Deployment

1. Obtain testnet STX from the [Stacks Testnet Faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Add your testnet deployer account to `~/.stacks/keychain.json` or use an environment variable for the mnemonic.

3. Deploy via the Stacks CLI or Hiro Platform:

```bash
stx deploy_contract railguard.clar railguard \
  --testnet \
  --fee 2000 \
  --nonce <your-nonce> \
  -t https://stacks-node-api.testnet.stacks.co
```

4. Confirm deployment on the [Stacks Testnet Explorer](https://explorer.hiro.so/?chain=testnet).

### Mainnet Deployment

1. Ensure your mainnet deployer address holds sufficient STX to cover the deployment fee.

2. Deploy:

```bash
stx deploy_contract railguard.clar railguard \
  --mainnet \
  --fee 5000 \
  --nonce <your-nonce> \
  -t https://stacks-node-api.mainnet.stacks.co
```

3. After deployment, confirm the contract address and call `add-reporter` to authorize the first data reporter.

---

## Usage Examples

The following examples use Clarinet console syntax. Replace principals with real addresses when targeting testnet or mainnet.

### Register a Processor

```clarity
(contract-call? .railguard register-processor "FastPay Inc")
```

### Authorize a Reporter

```clarity
;; Must be called by CONTRACT-OWNER
(contract-call? .railguard add-reporter 'ST2CY5V39NHDPWSXMW9QDT3HC3GD6Q6XX4CFRK9AG)
```

### Submit a Settled Transaction

```clarity
;; Settled in 100 blocks (fast tier), amount 1000000 micro-units
(contract-call? .railguard submit-record u1 u1000000 u1 u100)
```

### Submit a Failed Transaction

```clarity
;; Status u2 = failed; settle-blocks is irrelevant, pass u0
(contract-call? .railguard submit-record u1 u500000 u2 u0)
```

### Report a Chargeback

```clarity
;; Record ID u1 must have status = settled (u1)
(contract-call? .railguard report-chargeback u1)
```

### Resolve a Dispute

```clarity
;; Dispute ID u1, resolution u1 = resolved
(contract-call? .railguard resolve-dispute u1 u1)
```

### Read a Processor Scorecard

```clarity
(contract-call? .railguard get-scorecard u1)
```

### Compare Two Processors

```clarity
;; Returns u1 if processor 1 scores higher, u2 if processor 2 scores higher, u0 if equal
(contract-call? .railguard compare-processors u1 u2)
```

---

## License

This project is released under the MIT License. See `LICENSE` for details.