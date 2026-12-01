# Tickbook

**An on-chain central limit order book built for Monad.**

Tickbook is a spot-trading project for ERC-20 token pairs such as WETH/USDC. Its goal is to provide fully on-chain price-time priority matching, partial fills, order cancellation, batch order submission, and a live trading interface.

## Current implementation status

The initial development branch contains:

- the proposed protocol architecture;
- a Foundry project configuration;
- an initial market registry;
- an ERC-20 deposit and withdrawal balance ledger;
- starter unit tests and a Solidity CI workflow.

The order book, matching engine, order lifecycle, and production deployment are not implemented yet. No live contract addresses are published.

## Architecture

Read [the Tickbook architecture](docs/architecture.md) for the proposed market model, price representation, matching rules, custody and settlement design, security requirements, and implementation sequence.

## Development

Requirements:

- [Foundry](https://book.getfoundry.sh/)
- Solidity compiler 0.8.28 (installed by Foundry)
- OpenZeppelin Contracts 5.2.0
- forge-std 1.9.7

Install the pinned dependencies:

```bash
forge install OpenZeppelin/openzeppelin-contracts@v5.2.0
forge install foundry-rs/forge-std@v1.9.7
```

Build and run tests:

```bash
forge build
forge test -vvv
forge fmt --check
```

## Important

The current code is an early development foundation, not an audited or production-ready exchange. Use test tokens and local/test networks only until the matching engine, invariant tests, security review, and deployment verification are complete.
