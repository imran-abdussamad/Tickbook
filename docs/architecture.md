# Tickbook Architecture

**Status:** Proposed architecture for the first implementation  
**Target network:** Monad  
**Product:** On-chain central limit order book (CLOB) for ERC-20 token pairs

This document is the implementation baseline. It describes the intended MVP; it does not claim that the contracts, frontend, tests, or deployments already exist.

## 1. Product definition

Tickbook is an on-chain order-book exchange with a user-controlled smart-contract escrow model. The protocol holds deposited ERC-20 assets in an exchange contract while they are available, reserved for open orders, or credited after a trade. Users choose when to deposit and withdraw. Matching and settlement accounting happen on-chain.

A market is an explicitly ordered pair:

- **Base asset:** the asset being bought or sold (for example, WETH).
- **Quote asset:** the asset used to price the base asset (for example, USDC).
- **Example market:** WETH/USDC, where the displayed price is USDC per WETH.

The first release focuses on spot trading between approved ERC-20 tokens. It does not include leverage, margin, lending, perpetuals, cross-chain settlement, or an off-chain matching operator.

## 2. Core MVP requirements

1. Create and configure token-pair markets.
2. Deposit and withdraw supported ERC-20 tokens.
3. Place buy and sell limit orders.
4. Match crossing orders using price-time priority.
5. Support partial fills and resting orders.
6. Cancel open orders and release their remaining reserves.
7. Submit bounded batches of orders in one atomic transaction.
8. Provide an immediate-or-cancel (IOC) limit-order option.
9. Emit events sufficient for a frontend or indexer to reconstruct book changes and trades.
10. Pause new trading in an emergency without disabling withdrawals or order cancellation.

A market order without a user-defined price bound is intentionally excluded. A marketable IOC limit order provides taker execution with an explicit worst acceptable price.

## 3. Proposed technology

| Layer | Initial choice |
|---|---|
| Smart contracts | Solidity 0.8.x |
| Contract development | Foundry |
| Token transfers | OpenZeppelin SafeERC20 |
| Access control | OpenZeppelin access-control / ownership utilities |
| Reentrancy protection | OpenZeppelin ReentrancyGuard |
| Arithmetic | Full-precision multiplication/division helpers |
| Network | Monad EVM environment |
| Frontend | To be selected after the contract interface is stable |

Pin exact compiler and dependency versions when the project scaffold is created. Confirm Monad network IDs, RPC endpoints, explorer details, and deployment configuration from current official documentation before deployment.

## 4. Contract architecture

### MVP deployment unit

Start with one primary `TickbookExchange` contract and separate internal libraries/modules for the order book, price index, and arithmetic. This keeps custody, order reservation, matching, and settlement within one atomic state transition and avoids unnecessary cross-contract trust boundaries in the first release.

Potential modules:

- **Market registry:** market creation, token configuration, tick size, lot size, fee settings, and market status.
- **Balance ledger:** available balances, order-locked balances, deposits, and withdrawals.
- **Order book:** order storage, price levels, FIFO queues, and best-price lookup.
- **Matching engine:** crossing checks, partial fills, maker-price execution, and time-in-force handling.
- **Settlement accounting:** reserve consumption, price-improvement refunds, trade credits, and fee credits.

These are logical modules, not necessarily separate deployed contracts. Split custody into a dedicated vault only if security review or gas profiling shows a clear benefit.

### Market identity and configuration

A market is identified by a deterministic ID derived from its base and quote token addresses. The registry must reject zero addresses, identical base and quote assets, duplicate markets, unsupported tokens, and invalid tick/lot settings.

Each market stores at least:

- base token and quote token;
- configured token decimals;
- price tick;
- base-quantity lot size;
- minimum base quantity and quote-token notional;
- maker and taker fee rates;
- market enabled/disabled status.

Only an authorised market administrator may list assets or change market parameters. Market configuration changes must be emitted as events. Fee changes must not silently alter the fee terms of existing resting orders; snapshot applicable fee rates when an order is accepted.

## 5. Price and quantity representation

All on-chain amounts use integer token base units. No floating-point arithmetic is permitted.

Represent price as `priceX18`: quote-token raw units per base-token raw unit, scaled by (10^{18}).

For a fill:

`quoteAmount = floor(baseAmount * priceX18 / 1e18)`

Use full-precision `mulDiv` arithmetic and explicit rounding rules. The frontend converts this raw-unit price into a human-readable quote-token-per-base-token price using the configured token decimals.

Every order must satisfy:

- price is non-zero and aligned to the market tick;
- base quantity is non-zero and aligned to the market lot size;
- quantity and notional meet market minimums;
- all multiplication, fee, and reserve calculations are overflow-safe.

Use cumulative accounting for a resting maker order's executed quote amount and fees so splitting one maker order into multiple partial fills does not change its aggregate rounding outcome. Document and test all rounding boundaries before enabling live markets.

## 6. Order-book data structures

Each market has two independent sides:

- **Bids:** buy orders, sorted from highest price to lowest.
- **Asks:** sell orders, sorted from lowest price to highest.

At each price level, orders are stored in a FIFO queue. The first order at a price is the oldest eligible order and is matched first.

Proposed storage model:

- `Order`: owner, market ID, side, limit price, original quantity, remaining quantity, status, queue links, fee snapshot, and settlement-rounding state.
- `PriceLevel`: FIFO head, FIFO tail, aggregate remaining base quantity, and level metadata.
- `PriceIndex`: a balanced ordered index of active prices for each market side.
- `Market`: token pair and market configuration.
- `balances`: per-user, per-token available balances.
- `lockedBalances`: aggregate per-user, per-token amounts reserved by open orders.

Use a balanced price index (for example, a carefully tested red-black tree) rather than an unbounded linear scan to find or insert price levels. Cache or expose the best bid and best ask for efficient matching and reads. Remove a price level from the index when its final order is removed.

The price index and FIFO queue are security-critical. Their invariants need dedicated unit, fuzz, and invariant tests before integration with the matching engine.

## 7. Order lifecycle and matching rules

### Order types

- **GTC (good till cancelled):** match immediately against eligible resting orders; place any remaining quantity on the book.
- **IOC (immediate or cancel):** match immediately against eligible resting orders; cancel and unlock any unfilled remainder.

FOK (fill or kill), stop orders, and unbounded market orders are deferred until a later design review.

### Price-time priority

For an incoming buy order, match the lowest ask while that ask is at or below the incoming limit price.

For an incoming sell order, match the highest bid while that bid is at or above the incoming limit price.

At a given price, consume the oldest resting order first. Execute each trade at the resting maker order's price, not the incoming taker's limit price.

For each match:

1. Determine the executable quantity as the smaller of the incoming remainder and the resting order remainder.
2. Calculate quote notional and fees using the documented full-precision rounding policy.
3. Reduce the relevant locked reserves.
4. Credit the buyer with base tokens and the seller with quote tokens net of the seller's fee.
5. Credit protocol fees to the configured fee account.
6. Update both orders and emit the trade/order events.
7. Remove a fully filled order from its FIFO queue and remove an empty price level from the price index.

A partially filled maker remains at the front of its price-level queue until it is fully filled or cancelled. Its time priority must not reset after a partial fill.

### Self-trade prevention

The initial policy is **cancel the incoming taker order when it would trade against an order owned by the same address**. Release the incoming order's unused reserve and emit a clear cancellation reason. Do not execute a trade between the same owner.

### Batch orders

A batch is processed sequentially in the order supplied and is atomic: if a required operation reverts, the whole transaction reverts. Enforce a maximum batch length selected through gas benchmarking. Do not accept an unbounded array that can make a transaction impractical to execute.

## 8. Custody, balances, and settlement

Use an internal balance ledger to avoid ERC-20 transfers during the matching loop.

### Deposit

A user approves the exchange and deposits a supported token. The contract transfers the token in and credits the user's available balance. Verify the actual balance increase equals the requested amount. Fee-on-transfer and rebasing tokens are not supported in the MVP.

### Reserve on order placement

- A sell order reserves its base-token quantity.
- A buy order reserves enough quote tokens to cover its limit-price notional and the maximum applicable buyer fee.

Move the reserve from available to locked balance before the order can participate in matching. Reject orders with insufficient available funds.

### Trade settlement

The buyer's quote reserve is debited by the executed notional and buyer fee. The seller's base reserve is debited by the executed base quantity. The buyer receives an available base-token credit; the seller receives an available quote-token credit net of the seller fee; the protocol fee account receives the fees.

For a marketable buy order that executes below its limit price, release the price-improvement difference back to the buyer's available quote balance. Return all unused reserve when an IOC order ends or a GTC order is cancelled or fully completed.

### Withdraw

A user may withdraw only available funds. Update internal accounting before the external token transfer and protect the function against reentrancy. A trading pause must not block withdrawals or order cancellations.

### Solvency invariant

For each supported token, the exchange's actual token balance must cover all user available balances, all order-locked balances, and all protocol fee credits. Maintain this invariant across deposits, withdrawals, placements, fills, cancellations, and fee changes.

## 9. Fees and administration

Fees are denominated in the quote asset. The initial implementation caps each maker and taker rate at 100 basis points (1%) per market. Both sides of a trade may pay a fee. Revisit the fee schedule and cap through an explicit protocol decision before production deployment.

- A buyer pays their fee in addition to trade notional.
- A seller pays their fee by receiving trade notional less the fee.
- Fee rates applicable to an order are snapshotted when that order is accepted.
- Fee rounding must be cumulative and deterministic to prevent partial-fill fragmentation from changing the total fee.
- Fee credits remain withdrawable by the configured fee recipient.

Administrative permissions should be minimised. Use a multisig-controlled administrator for production. Separate market listing/configuration permissions from emergency pause permissions where practical. Emit events for every administrative change.

Emergency pause should stop new order placement and other risk-increasing actions. It must not trap user funds: cancellation and withdrawal paths remain available.

## 10. Security requirements

- Use SafeERC20 and a strict token allowlist.
- Reject fee-on-transfer, rebasing, and unsupported non-standard tokens.
- Apply checks-effects-interactions and reentrancy protection to external token-transfer paths.
- Never make external token transfers inside the matching loop.
- Bound batch size and any other user-controlled loops.
- Validate market, side, price, quantity, order status, and balances before state changes.
- Use safe full-precision arithmetic and explicit rounding rules.
- Prevent duplicate order insertion, double cancellation, double settlement, and stale price-level references.
- Ensure partial fills preserve FIFO priority.
- Ensure a paused market cannot accept new orders while users can still cancel and withdraw.
- Test malicious token behaviour and failed ERC-20 transfers.
- Do not describe the protocol as audited or production-secure until an independent security review has been completed.

## 11. Events and read interface

At minimum, emit:

- `MarketCreated` and `MarketUpdated`;
- `Deposit` and `Withdrawal`;
- `OrderPlaced`;
- `OrderUpdated` or `OrderFilled`;
- `OrderCancelled`;
- `Trade` with market, maker, taker, price, base quantity, quote quantity, and order IDs;
- `FeeAccrued`;
- `MarketPaused` / `MarketUnpaused` or equivalent administrative events.

Expose read methods for market configuration, available balances, locked balances, order details, best bid/ask, price-level aggregates, and bounded order-book depth. Avoid returning an unbounded full order book from a single call. The frontend can combine bounded reads with event indexing.

## 12. Testing strategy

### Unit tests

- Market creation and invalid market configuration.
- Deposit, withdrawal, and insufficient-balance behaviour.
- Buy and sell order placement.
- Crossing and non-crossing orders.
- Price priority and FIFO time priority.
- Full fills, partial fills, and multiple fills.
- GTC and IOC behaviour.
- Cancellation and reserve release.
- Price improvement refunds.
- Batch success and atomic batch failure.
- Self-trade prevention.
- Maker/taker fee accounting and rounding.
- Empty price-level removal and best-price updates.
- Pause behaviour and administrative permissions.

### Fuzz and invariant tests

- Available plus locked accounting never exceeds deposited assets after accounting for withdrawals and fees.
- Contract token balances always cover all user and fee liabilities.
- No order can be filled or cancelled beyond its remaining quantity.
- No resting ask is below a resting bid after matching completes, unless a documented exceptional state explains it.
- Best bid and best ask always agree with the price index.
- FIFO order is preserved within each price level.
- No self-trade is recorded.
- Aggregate fills never exceed original order quantities.
- Repeated partial fills produce the same aggregate notional and fees as the documented cumulative-rounding calculation.

### Integration and deployment tests

Run local Foundry tests first, then test against the official Monad test environment using verified network configuration. Do not publish a mainnet address until deployment and verification are independently confirmed.

## 13. Implementation sequence

1. Scaffold Foundry, pin dependencies, and add CI.
2. Implement token configuration, deposits, withdrawals, and balance invariants.
3. Implement the balanced price index and FIFO price-level queues.
4. Implement order placement, cancellation, and order lifecycle events.
5. Implement matching, partial fills, settlement, and fee accounting.
6. Add IOC and bounded batch operations.
7. Complete unit, fuzz, invariant, and gas tests.
8. Review the contract design and threat model before testnet deployment.
9. Define the frontend contract interface and build the trading terminal.
10. Test the full user journey on Monad testnet before production planning.

## 14. Decisions to confirm before production

The architecture supports the requested token-pair model. The following parameters must be confirmed before production deployment:

- initial token pairs and token allowlist;
- maker/taker fee schedule and fee recipient;
- market tick sizes, lot sizes, and minimum notionals;
- maximum batch size based on measured gas;
- final price-index implementation and its audited invariants;
- market-admin and emergency-pause governance;
- exact Monad deployment environment and verification process.

These are explicit configuration and release decisions, not assumptions to hide in contract code.
