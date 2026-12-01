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
    bytes32 internal marketId;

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
        uint256 amount = 3e18;
        baseToken.mint(alice, amount);

        vm.startPrank(alice);
        baseToken.approve(address(exchange), amount);
        exchange.deposit(address(baseToken), amount);
        vm.stopPrank();

        assertEq(exchange.availableBalances(alice, address(baseToken)), amount);
        assertEq(baseToken.balanceOf(address(exchange)), amount);
    }

    function testWithdrawReturnsAvailableFunds() public {
        uint256 depositAmount = 3e6;
        uint256 withdrawAmount = 1e6;
        quoteToken.mint(alice, depositAmount);

        vm.startPrank(alice);
        quoteToken.approve(address(exchange), depositAmount);
        exchange.deposit(address(quoteToken), depositAmount);
        exchange.withdraw(address(quoteToken), withdrawAmount);
        vm.stopPrank();

        assertEq(exchange.availableBalances(alice, address(quoteToken)), 2e6);
        assertEq(quoteToken.balanceOf(alice), 1e6);
        assertEq(quoteToken.balanceOf(address(exchange)), 2e6);
    }

    function testWithdrawStillWorksWhenTradingIsPaused() public {
        uint256 amount = 1e6;
        quoteToken.mint(alice, amount);

        vm.startPrank(alice);
        quoteToken.approve(address(exchange), amount);
        exchange.deposit(address(quoteToken), amount);
        vm.stopPrank();

        exchange.pauseTrading();

        vm.prank(alice);
        exchange.withdraw(address(quoteToken), amount);

        assertEq(exchange.availableBalances(alice, address(quoteToken)), 0);
        assertEq(quoteToken.balanceOf(alice), amount);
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
        vm.expectRevert(TickbookExchange.MarketFeeTooHigh.selector);
        exchange.setMarketFees(marketId, TickbookExchange.MAX_FEE_BPS() + 1, 0);
    }

    function testNonOwnerCannotChangeTokenConfiguration() public {
        vm.prank(alice);
        vm.expectRevert();
        exchange.setTokenConfig(address(baseToken), 18, false);
    }
}
