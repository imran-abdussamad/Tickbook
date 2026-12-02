# Tickbook Architecture

**Status:** MVP implementation baseline  
**Target network:** Monad  
**Product:** On-chain central limit order book (CLOB) for ERC-20 token pairs

Tickbook is a spot exchange for explicitly configured ERC-20 pairs such as WETH/USDC. Deposited assets are held in smart-contract escrow and represented by internal available and locked balances. Matching and settlement accounting happen atomically on-chain.

## Implemented in the current development branch

- Market registry with token decimals, tick size, lot size, minimum order constraints, and fee configuration.
- ERC-20 deposits and withdrawals using SafeERC20 and exact deposit balance-delta checks.
- Internal available and locked balance ledgers.
- AVL price index for active bid and ask price levels.
- FIFO doubly linked order queues at each price.
- Bounded aggregated order-book depth reads, best price first.
- GTC and IOC limit orders.
- Price-time priority matching at the resting maker price.
- Partial fills, order cancellation, self-trade prevention, and bounded atomic order batches.
- Internal settlement with maker/taker fee snapshots and escrow refunds.
- Foundry unit tests for market, escrow, matching, FIFO/price priority, partial fills, cancellation, fees, batch atomicity, and AVL price-level deletion, plus a GitHub Actions build/test workflow.

The branch is an early implementation. It has not yet been compiled or tested in this execution environment, audited, deployed, or verified on Monad. CI results must be checked after GitHub runs the workflow.

## 1. Market model

A market has a base token and a quote token. WETH/USDC means the base asset is WETH and prices are denominated in USDC per WETH.

All token amounts use integer base units. Prices are represented as quote-token raw units per base-token raw unit, scaled by 1e18:

`quoteAmount = floor(baseAmount * priceX18 / 1e18)`

The frontend must apply token decimals when displaying human-readable prices. No floating-point arithmetic is used on-chain.

## 2. Price index and time priority

Each market has independent bid and ask AVL trees.

- The bid tree is ordered by price; its maximum key is the best bid.
- The ask tree is ordered by price; its minimum key is the best ask.
- A price level contains a FIFO doubly linked queue of order IDs.
- A new order at an existing price is appended to the queue tail.
- A partial fill does not change the maker's queue position.
- An empty price level is removed from the AVL tree.

AVL rotations keep price insertion, removal, and best-price lookup logarithmic in the number of active price levels. FIFO queue operations are constant time.

## 3. Order lifecycle

Supported time-in-force values:

- **GTC:** execute against crossing orders; rest any remaining quantity if it does not cross the book.
- **IOC:** execute immediately against crossing orders; cancel and refund any remainder.

A market order without a price bound is excluded. A marketable IOC limit order provides bounded taker execution.

For an incoming buy, the engine matches the lowest ask while ask price is no greater than the buy limit. For an incoming sell, it matches the highest bid while bid price is no lower than the sell limit. At each price level, the oldest order is matched first. Trades execute at the resting maker's price.

The initial self-trade policy cancels the incoming order's remaining quantity if its next eligible maker order belongs to the same address. Prior fills in that incoming transaction remain settled; the conflicting maker order remains on the book.

## 4. Escrow and settlement

A sell order locks its base-token quantity. A buy order locks enough quote tokens for its limit-price notional, the maximum applicable maker/taker fee, and a small fee-rounding buffer.

For each fill:

1. Calculate the quote notional using integer full-precision multiplication/division.
2. Accrue maker and taker fees using cumulative per-order role accounting.
3. Debit the buyer's quote reserve and retain enough reserve for any unfilled remainder.
4. Debit the seller's locked base amount.
5. Credit the buyer with base tokens.
6. Credit the seller with quote proceeds net of the seller fee.
7. Credit both fees to the protocol fee recipient.
8. Update order quantities, price-level aggregates, and events.

The buyer's remaining reserve is recomputed from the unfilled quantity and its original limit price. Any excess, including price improvement, is released to the buyer. Cancellations release all remaining reserve. No ERC-20 transfer occurs inside the matching loop.

Fee rates are snapshotted into each order at placement. The initial cap is 100 basis points per maker or taker fee. Both sides of a trade may pay a fee. Fees are accumulated separately for maker-role and taker-role fills to reduce fill-fragmentation rounding differences. Buyer reserves include a small rounding buffer that is consumed only if necessary and refunded when the order completes or is cancelled.

## 5. Bounded execution

- Maximum batch length: 10 orders.
- Maximum maker matches per incoming order: 20.
- A batch is atomic and processes orders sequentially.
- If a GTC order reaches the match bound while it would still cross the book, the transaction reverts rather than creating a crossed book.
- An IOC order cancels any unfilled remainder after its bounded matching attempt.

These initial limits require gas benchmarking on local EVM and Monad testnet before they are treated as final protocol parameters.

## 6. Security assumptions and limitations

- Only administrator-approved ERC-20 tokens are supported.
- Fee-on-transfer and rebasing assets are not supported.
- Deposit checks the exact token balance increase.
- Withdrawals and cancellations remain available during emergency pause.
- Matching uses internal accounting; external token transfers are restricted to deposit and withdrawal paths.
- The owner controls token listings, market settings, fee recipient, and emergency pause in this early version. Production governance should move to a multisig and be reviewed.
- The current implementation is not audited and is not production-ready.

## 7. Testing requirements

The Foundry suite covers market configuration, deposits, withdrawals, price priority, FIFO order priority, partial fills, GTC/IOC behaviour, cancellation, price-improvement refunds, self-trade prevention, fee settlement, batch atomicity, pause behaviour, and match-bound protection.

Before testnet deployment, add fuzz and invariant tests for:

- AVL ordering, balance factors, and index consistency;
- FIFO links and price-level aggregates;
- total escrow liabilities never exceeding token balances;
- no overfills, double fills, or double cancellations;
- no self-trades;
- no crossed resting book after a successful transaction;
- reserve sufficiency under arbitrary partial-fill sequences;
- fee rounding and reserve accounting across role changes;
- gas limits for realistic books and batch sizes.

## 8. Next implementation stages

1. Compile and run the Foundry suite in CI; fix all failures.
2. Add dedicated AVL and order-book invariant tests.
3. Benchmark gas for worst-case matching and batch operations.
4. Complete a security review and threat model.
5. Verify Monad testnet configuration and deploy only after test results are clean.
6. Build the frontend against the stable contract ABI and event model.
