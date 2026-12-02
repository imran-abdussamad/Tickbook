# Tickbook

**An on-chain central limit order book built for Monad.**

Tickbook is a spot-trading project for ERC-20 token pairs such as WETH/USDC. It is designed around fully on-chain price-time priority matching, partial fills, order cancellation, bounded batch order submission, and a live trading interface.

## Current implementation

The development branch includes:

- an AVL price index for active bid and ask levels;
- FIFO order queues at each price;
- GTC and IOC limit orders;
- bounded aggregated bid/ask depth reads;
- maker-price matching with partial fills;
- internal ERC-20 escrow accounting and withdrawals;
- cancellation, self-trade prevention, and bounded atomic batches;
- maker/taker fee snapshots, settlement events, and reserve refunds;
- Foundry tests and a GitHub Actions workflow.

The contracts are early-stage and have not yet been audited or deployed. No live contract addresses are published. The frontend and indexer are not implemented in this branch.

## Architecture

See [docs/architecture.md](docs/architecture.md) for the market model, matching rules, AVL/FIFO data structures, settlement, security assumptions, and implementation plan.

## Development

Requirements:

- [Foundry](https://book.getfoundry.sh/)
- Solidity compiler 0.8.28
- OpenZeppelin Contracts 5.2.0
- forge-std 1.9.7

Install the pinned dependencies:

```bash
forge install OpenZeppelin/openzeppelin-contracts@v5.2.0
forge install foundry-rs/forge-std@v1.9.7
```

Build and test:

```bash
forge fmt --check
forge build --sizes
forge test -vvv
```

Use test tokens and local/test networks only. The matching engine requires successful CI, invariant testing, gas benchmarking, and independent security review before production use.
