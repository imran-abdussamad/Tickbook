// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Test} from "forge-std/Test.sol";
import {TickbookExchange} from "../src/TickbookExchange.sol";
import {MockERC20} from "./mocks/MockERC20.sol";

contract TickbookExchangeTest is Test {
    TickbookExchange internal exchange;
    MockERC20 internal baseToken;
    MockERC20 internal quoteToken;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    bytes32 internal marketId;
    uint128 internal constant ONE_BASE = 1e18;
    uint128 internal constant PRICE_3000 = 3_000_000_000;
    uint128 internal constant PRICE_2900 = 2_900_000_000;
    uint128 internal constant PRICE_3100 = 3_100_000_000;

    function setUp() public {
        exchange = new TickbookExchange(address(this));
        baseToken = new MockERC20("Wrapped Ether", "WETH", 18);
        quoteToken = new MockERC20("USD Coin", "USDC", 6);

        exchange.setTokenConfig(address(baseToken), 18, true);
        exchange.setTokenConfig(address(quoteToken), 6, true);

        marketId = exchange.createMarket(
            address(baseToken),
            address(quoteToken),
            1_000_000,
            1e12,
            1e12,
            1,
            0,
            0
        );
    }

    function testCreateMarketStoresPairAndConfiguration() public view {
        TickbookExchange.Market memory config = exchange.getMarket(marketId);

        assertEq(config.baseToken, address(baseToken));
        assertEq(config.quoteToken, address(quoteToken));
        assertEq(config.baseDecimals, 18);
        assertEq(config.quoteDecimals, 6);
        assertEq(config.priceTickX18, 1_000_000);
        assertEq(config.lotSize, 1e12);
        assertTrue(config.enabled);
        assertEq(exchange.marketCount(), 1);
    }

    function testMarketIdUsesOrderedTokenPair() public view {
        bytes32 expected = keccak256(abi.encode(address(baseToken), address(quoteToken)));
        assertEq(marketId, expected);
    }

    function testDepositCreditsAvailableBalance() public {
        _deposit(alice, baseToken, 3e18);

        assertEq(exchange.availableBalances(alice, address(baseToken)), 3e18);
        assertEq(baseToken.balanceOf(address(exchange)), 3e18);
    }

    function testWithdrawReturnsAvailableFunds() public {
        _deposit(alice, quoteToken, 3e6);

        vm.prank(alice);
        exchange.withdraw(address(quoteToken), 1e6);

        assertEq(exchange.availableBalances(alice, address(quoteToken)), 2e6);
        assertEq(quoteToken.balanceOf(alice), 1e6);
        assertEq(quoteToken.balanceOf(address(exchange)), 2e6);
    }

    function testWithdrawStillWorksWhenTradingIsPaused() public {
        _deposit(alice, quoteToken, 1e6);
        exchange.pauseTrading();

        vm.prank(alice);
        exchange.withdraw(address(quoteToken), 1e6);

        assertEq(exchange.availableBalances(alice, address(quoteToken)), 0);
        assertEq(quoteToken.balanceOf(alice), 1e6);
    }

    function testDepositIsBlockedWhenTradingIsPaused() public {
        exchange.pauseTrading();
        quoteToken.mint(alice, 1e6);

        vm.startPrank(alice);
        quoteToken.approve(address(exchange), 1e6);
        vm.expectRevert();
        exchange.deposit(address(quoteToken), 1e6);
        vm.stopPrank();
    }

    function testCannotCreateMarketWithUnapprovedToken() public {
        MockERC20 unapproved = new MockERC20("Unapproved", "NOPE", 18);

        vm.expectRevert(
            abi.encodeWithSelector(TickbookExchange.TokenNotEnabled.selector, address(unapproved))
        );
        exchange.createMarket(
            address(unapproved),
            address(quoteToken),
            1,
            1,
            1,
            1,
            0,
            0
        );
    }

    function testCannotCreateMarketWithSameTokenOnBothSides() public {
        vm.expectRevert(TickbookExchange.InvalidMarketParameters.selector);
        exchange.createMarket(
            address(baseToken),
            address(baseToken),
            1,
            1,
            1,
            1,
            0,
            0
        );
    }

    function testCannotCreateDuplicateMarket() public {
        vm.expectRevert(TickbookExchange.MarketAlreadyExists.selector);
        exchange.createMarket(
            address(baseToken),
            address(quoteToken),
            1_000_000,
            1e12,
            1e12,
            1,
            0,
            0
        );
    }

    function testFeeRatesCannotExceedProtocolCap() public {
        uint16 tooHigh = exchange.MAX_FEE_BPS() + 1;
        vm.expectRevert(TickbookExchange.MarketFeeTooHigh.selector);
        exchange.setMarketFees(marketId, tooHigh, 0);
    }

    function testNonOwnerCannotChangeTokenConfiguration() public {
        vm.prank(alice);
        vm.expectRevert();
        exchange.setTokenConfig(address(baseToken), 18, false);
    }

    function testCrossingOrdersMatchAndSettleBalances() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(bob, quoteToken, 3e9);

        vm.prank(alice);
        uint256 askId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        uint256 bidId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        TickbookExchange.Order memory ask = exchange.getOrder(askId);
        TickbookExchange.Order memory bid = exchange.getOrder(bidId);

        assertEq(uint256(ask.status), uint256(TickbookExchange.OrderStatus.Filled));
        assertEq(uint256(bid.status), uint256(TickbookExchange.OrderStatus.Filled));
        assertEq(exchange.availableBalances(bob, address(baseToken)), ONE_BASE);
        assertEq(exchange.availableBalances(alice, address(quoteToken)), 3e9);
        assertEq(exchange.lockedBalances(alice, address(baseToken)), 0);
        assertEq(exchange.lockedBalances(bob, address(quoteToken)), 0);
    }

    function testPartialFillLeavesMakerOrderAtItsPriceLevel() public {
        _deposit(alice, baseToken, 2e18);
        _deposit(bob, quoteToken, 3e9);

        vm.prank(alice);
        uint256 askId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            2e18,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        TickbookExchange.Order memory ask = exchange.getOrder(askId);
        (bool exists, uint128 bestPrice, uint256 totalBase, uint64 count) =
            exchange.getBestPrice(marketId, TickbookExchange.Side.Sell);

        assertTrue(exists);
        assertEq(bestPrice, PRICE_3000);
        assertEq(totalBase, ONE_BASE);
        assertEq(count, 1);
        assertEq(ask.remainingBaseAmount, ONE_BASE);
        assertTrue(ask.resting);
        assertEq(exchange.lockedBalances(alice, address(baseToken)), ONE_BASE);
        assertEq(exchange.availableBalances(alice, address(quoteToken)), 3e9);
    }

    function testLowestAskHasPricePriority() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(carol, baseToken, ONE_BASE);
        _deposit(bob, quoteToken, 3e9);

        vm.prank(alice);
        uint256 highAsk = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(carol);
        uint256 lowAsk = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(
            uint256(exchange.getOrder(lowAsk).status),
            uint256(TickbookExchange.OrderStatus.Filled)
        );
        assertEq(
            uint256(exchange.getOrder(highAsk).status),
            uint256(TickbookExchange.OrderStatus.Open)
        );
        assertEq(exchange.availableBalances(bob, address(quoteToken)), 100_000_000);
    }

    function testFIFOIsPreservedAtTheSamePrice() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(carol, baseToken, ONE_BASE);
        _deposit(bob, quoteToken, 3e9);

        vm.prank(alice);
        uint256 firstAsk = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(carol);
        uint256 secondAsk = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(
            uint256(exchange.getOrder(firstAsk).status),
            uint256(TickbookExchange.OrderStatus.Filled)
        );
        assertEq(
            uint256(exchange.getOrder(secondAsk).status),
            uint256(TickbookExchange.OrderStatus.Open)
        );
        (uint256 head,, uint256 totalBase, uint64 count) =
            exchange.getPriceLevel(marketId, TickbookExchange.Side.Sell, PRICE_3000);
        assertEq(head, secondAsk);
        assertEq(totalBase, ONE_BASE);
        assertEq(count, 1);
    }

    function testPriceImprovementIsReturnedToBuyer() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(bob, quoteToken, 3e9);

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(exchange.availableBalances(bob, address(quoteToken)), 100_000_000);
    }

    function testCancellationReleasesRemainingBaseReserve() public {
        _deposit(alice, baseToken, ONE_BASE);

        vm.prank(alice);
        uint256 orderId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(alice);
        exchange.cancelOrder(orderId);

        TickbookExchange.Order memory order = exchange.getOrder(orderId);
        assertEq(uint256(order.status), uint256(TickbookExchange.OrderStatus.Cancelled));
        assertEq(order.remainingBaseAmount, 0);
        assertFalse(order.resting);
        assertEq(exchange.availableBalances(alice, address(baseToken)), ONE_BASE);
        assertEq(exchange.lockedBalances(alice, address(baseToken)), 0);
    }

    function testIOCRemainderDoesNotRestAndReserveIsReturned() public {
        _deposit(bob, quoteToken, 3e9);

        vm.prank(bob);
        uint256 orderId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.IOC
        );

        TickbookExchange.Order memory order = exchange.getOrder(orderId);
        assertEq(uint256(order.status), uint256(TickbookExchange.OrderStatus.Cancelled));
        assertEq(order.remainingBaseAmount, 0);
        assertFalse(order.resting);
        assertEq(exchange.availableBalances(bob, address(quoteToken)), 3e9);
        assertEq(exchange.lockedBalances(bob, address(quoteToken)), 0);
    }

    function testSelfTradePreventionCancelsIncomingOrder() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(alice, quoteToken, 3e9);

        vm.prank(alice);
        uint256 askId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(alice);
        uint256 bidId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(
            uint256(exchange.getOrder(askId).status),
            uint256(TickbookExchange.OrderStatus.Open)
        );
        assertEq(
            uint256(exchange.getOrder(bidId).status),
            uint256(TickbookExchange.OrderStatus.Cancelled)
        );
        assertEq(exchange.lockedBalances(alice, address(baseToken)), ONE_BASE);
        assertEq(exchange.availableBalances(alice, address(quoteToken)), 3e9);
    }

    function testBuyOrderCanRestAndBeFilledByIncomingSell() public {
        _deposit(bob, quoteToken, 3e9);
        _deposit(alice, baseToken, ONE_BASE);

        vm.prank(bob);
        uint256 bidId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(
            uint256(exchange.getOrder(bidId).status),
            uint256(TickbookExchange.OrderStatus.Filled)
        );
        assertEq(exchange.availableBalances(bob, address(baseToken)), ONE_BASE);
        assertEq(exchange.availableBalances(alice, address(quoteToken)), 3e9);
    }

    function testMakerAndTakerFeesAreCreditedToFeeRecipient() public {
        exchange.setMarketFees(marketId, 100, 100);
        uint256 quoteReserve = 3e9 + 30_000_000 + 2;
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(bob, quoteToken, quoteReserve);

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(exchange.availableBalances(alice, address(quoteToken)), 2_970_000_000);
        assertEq(exchange.availableBalances(address(this), address(quoteToken)), 60_000_000);
        assertEq(exchange.availableBalances(bob, address(quoteToken)), 2);
        assertEq(exchange.lockedBalances(bob, address(quoteToken)), 0);
    }

    function testBestAskMovesAfterPriceLevelCancellation() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(bob, baseToken, ONE_BASE);
        _deposit(carol, baseToken, ONE_BASE);

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        uint256 lowestAsk = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(carol);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3100,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        exchange.cancelOrder(lowestAsk);

        (bool exists, uint128 bestPrice,,) =
            exchange.getBestPrice(marketId, TickbookExchange.Side.Sell);
        assertTrue(exists);
        assertEq(bestPrice, PRICE_3000);
    }

    function testBatchOrderFailureRevertsAllEarlierOrders() public {
        _deposit(alice, baseToken, 2e18);

        TickbookExchange.OrderRequest[] memory requests =
            new TickbookExchange.OrderRequest[](2);
        requests[0] = TickbookExchange.OrderRequest({
            marketId: marketId,
            side: TickbookExchange.Side.Sell,
            priceX18: PRICE_3000,
            baseAmount: uint128(ONE_BASE),
            timeInForce: TickbookExchange.TimeInForce.GTC
        });
        requests[1] = TickbookExchange.OrderRequest({
            marketId: bytes32(uint256(123)),
            side: TickbookExchange.Side.Sell,
            priceX18: PRICE_3000,
            baseAmount: uint128(ONE_BASE),
            timeInForce: TickbookExchange.TimeInForce.GTC
        });

        vm.prank(alice);
        vm.expectRevert(TickbookExchange.InvalidMarket.selector);
        exchange.placeLimitOrders(requests);

        assertEq(exchange.nextOrderId(), 1);
        assertEq(exchange.availableBalances(alice, address(baseToken)), 2e18);
        assertEq(exchange.lockedBalances(alice, address(baseToken)), 0);
    }

    function testDisabledMarketStillAllowsCancellation() public {
        _deposit(alice, baseToken, ONE_BASE);

        vm.prank(alice);
        uint256 orderId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        exchange.setMarketStatus(marketId, false);

        vm.prank(alice);
        exchange.cancelOrder(orderId);

        assertEq(exchange.availableBalances(alice, address(baseToken)), ONE_BASE);
    }

    function testCannotPlaceAnOrderOnDisabledMarket() public {
        exchange.setMarketStatus(marketId, false);
        _deposit(alice, baseToken, ONE_BASE);

        vm.prank(alice);
        vm.expectRevert(TickbookExchange.MarketDisabled.selector);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );
    }

    function testMatchLimitRevertsRatherThanRestingAcrossBook() public {
        _deposit(alice, baseToken, 22e18);
        _deposit(bob, quoteToken, 22 * 3e9);

        for (uint256 i; i < 21; ++i) {
            vm.prank(alice);
            exchange.placeLimitOrder(
                marketId,
                TickbookExchange.Side.Sell,
                PRICE_3000,
                uint128(ONE_BASE),
                TickbookExchange.TimeInForce.GTC
            );
        }

        vm.prank(bob);
        vm.expectRevert(TickbookExchange.MatchingLimitExceeded.selector);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            uint128(21e18),
            TickbookExchange.TimeInForce.GTC
        );
    }

    function testWithdrawalsAndCancellationsRemainAvailableWhenPaused() public {
        _deposit(alice, baseToken, ONE_BASE);
        vm.prank(alice);
        uint256 orderId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        exchange.pauseTrading();

        vm.prank(alice);
        exchange.cancelOrder(orderId);
        vm.prank(alice);
        exchange.withdraw(address(baseToken), ONE_BASE);

        assertEq(baseToken.balanceOf(alice), ONE_BASE);
    }


    function testAvlIndexRemainsOrderedAfterDeletingAnInternalPrice() public {
        address[6] memory sellers = [
            alice,
            bob,
            carol,
            makeAddr("dave"),
            makeAddr("erin"),
            makeAddr("frank")
        ];
        uint128[6] memory prices = [
            PRICE_3000,
            PRICE_2900,
            PRICE_3100,
            uint128(2_800_000_000),
            uint128(3_200_000_000),
            uint128(2_950_000_000)
        ];
        uint256[6] memory orderIds;

        for (uint256 i; i < sellers.length; ++i) {
            _deposit(sellers[i], baseToken, ONE_BASE);
            vm.prank(sellers[i]);
            orderIds[i] = exchange.placeLimitOrder(
                marketId,
                TickbookExchange.Side.Sell,
                prices[i],
                ONE_BASE,
                TickbookExchange.TimeInForce.GTC
            );
        }

        // This insertion order makes the 3,000 price an internal AVL node.
        vm.prank(sellers[0]);
        exchange.cancelOrder(orderIds[0]);
        (bool exists, uint128 bestPrice,,) =
            exchange.getBestPrice(marketId, TickbookExchange.Side.Sell);
        assertTrue(exists);
        assertEq(bestPrice, 2_800_000_000);

        vm.prank(sellers[3]);
        exchange.cancelOrder(orderIds[3]);
        (exists, bestPrice,,) =
            exchange.getBestPrice(marketId, TickbookExchange.Side.Sell);
        assertTrue(exists);
        assertEq(bestPrice, PRICE_2900);

        vm.prank(sellers[1]);
        exchange.cancelOrder(orderIds[1]);
        (exists, bestPrice,,) =
            exchange.getBestPrice(marketId, TickbookExchange.Side.Sell);
        assertTrue(exists);
        assertEq(bestPrice, 2_950_000_000);
    }

    function testSellTakerMatchesHighestBidFirst() public {
        _deposit(bob, quoteToken, 2_900_000_000);
        _deposit(carol, quoteToken, 3_100_000_000);
        _deposit(alice, baseToken, ONE_BASE);

        vm.prank(bob);
        uint256 lowerBid = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(carol);
        uint256 higherBid = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3100,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        assertEq(
            uint256(exchange.getOrder(higherBid).status),
            uint256(TickbookExchange.OrderStatus.Filled)
        );
        assertEq(
            uint256(exchange.getOrder(lowerBid).status),
            uint256(TickbookExchange.OrderStatus.Open)
        );
        (bool exists, uint128 bestBid,,) =
            exchange.getBestPrice(marketId, TickbookExchange.Side.Buy);
        assertTrue(exists);
        assertEq(bestBid, PRICE_2900);
        assertEq(exchange.availableBalances(alice, address(quoteToken)), 3_100_000_000);
    }


    function testPartialBuyFillReleasesPriceImprovementButKeepsRemainderReserve() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(bob, quoteToken, 6e9);

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        vm.prank(bob);
        uint256 bidId = exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            uint128(2e18),
            TickbookExchange.TimeInForce.GTC
        );

        TickbookExchange.Order memory bid = exchange.getOrder(bidId);
        assertEq(bid.remainingBaseAmount, ONE_BASE);
        assertTrue(bid.resting);
        assertEq(exchange.lockedBalances(bob, address(quoteToken)), 3e9);
        assertEq(exchange.availableBalances(bob, address(quoteToken)), 100_000_000);
    }


    function testAskDepthIsAscendingAndBounded() public {
        _deposit(alice, baseToken, ONE_BASE);
        _deposit(bob, baseToken, ONE_BASE);
        _deposit(carol, baseToken, ONE_BASE);

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );
        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );
        vm.prank(carol);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Sell,
            PRICE_3100,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        (uint128[] memory prices, uint256[] memory quantities, uint64[] memory counts, uint8 n) =
            exchange.getDepth(marketId, TickbookExchange.Side.Sell, 2);
        assertEq(n, 2);
        assertEq(prices[0], PRICE_2900);
        assertEq(prices[1], PRICE_3000);
        assertEq(quantities[0], ONE_BASE);
        assertEq(counts[0], 1);
    }

    function testBidDepthIsDescending() public {
        _deposit(alice, quoteToken, 3e9);
        _deposit(bob, quoteToken, 2_900_000_000);
        _deposit(carol, quoteToken, 3_100_000_000);

        vm.prank(alice);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3000,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );
        vm.prank(bob);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_2900,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );
        vm.prank(carol);
        exchange.placeLimitOrder(
            marketId,
            TickbookExchange.Side.Buy,
            PRICE_3100,
            ONE_BASE,
            TickbookExchange.TimeInForce.GTC
        );

        (uint128[] memory prices,,, uint8 n) =
            exchange.getDepth(marketId, TickbookExchange.Side.Buy, 3);
        assertEq(n, 3);
        assertEq(prices[0], PRICE_3100);
        assertEq(prices[1], PRICE_3000);
        assertEq(prices[2], PRICE_2900);
    }

    function testDepthRejectsUnboundedRequests() public {
        vm.expectRevert(TickbookExchange.DepthTooLarge.selector);
        exchange.getDepth(
            marketId,
            TickbookExchange.Side.Buy,
            exchange.MAX_DEPTH_LEVELS() + 1
        );
    }

    function _deposit(address user, MockERC20 token, uint256 amount) internal {
        token.mint(user, amount);
        vm.startPrank(user);
        token.approve(address(exchange), amount);
        exchange.deposit(address(token), amount);
        vm.stopPrank();
    }
}
