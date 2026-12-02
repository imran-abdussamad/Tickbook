// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

import {TickbookPriceTree} from "./libraries/TickbookPriceTree.sol";

/// @title TickbookExchange
/// @notice On-chain spot order book with ERC-20 escrow, price-time matching, and internal settlement.
/// @dev Initial implementation. It is not audited and must not be used with production funds.
contract TickbookExchange is Ownable2Step, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;
    using TickbookPriceTree for TickbookPriceTree.Tree;

    uint256 public constant BPS = 10_000;
    uint256 public constant WAD = 1e18;
    uint16 public constant MAX_FEE_BPS = 100;
    uint8 public constant MAX_TOKEN_DECIMALS = 18;
    uint256 public constant MAX_BATCH_ORDERS = 10;
    uint256 public constant MAX_MATCHES_PER_ORDER = 20;
    uint8 public constant MAX_DEPTH_LEVELS = 50;
    uint256 private constant FEE_ROUNDING_BUFFER = 2;

    enum Side {
        Buy,
        Sell
    }

    enum TimeInForce {
        GTC,
        IOC
    }

    enum OrderStatus {
        None,
        Open,
        Filled,
        Cancelled
    }

    enum CancelReason {
        User,
        ImmediateOrCancel,
        SelfTradePrevention
    }

    struct TokenConfig {
        uint8 decimals;
        bool enabled;
    }

    struct Market {
        address baseToken;
        address quoteToken;
        uint8 baseDecimals;
        uint8 quoteDecimals;
        uint128 priceTickX18;
        uint128 lotSize;
        uint128 minBaseAmount;
        uint128 minQuoteNotional;
        uint16 makerFeeBps;
        uint16 takerFeeBps;
        bool enabled;
    }

    struct OrderRequest {
        bytes32 marketId;
        Side side;
        uint128 priceX18;
        uint128 baseAmount;
        TimeInForce timeInForce;
    }

    struct Order {
        address owner;
        bytes32 marketId;
        uint128 priceX18;
        uint128 originalBaseAmount;
        uint128 remainingBaseAmount;
        uint128 executedBaseAmount;
        uint256 executedQuoteAmount;
        uint256 lockedBaseRemaining;
        uint256 lockedQuoteRemaining;
        uint256 roundingBufferRemaining;
        uint256 makerQuoteFilled;
        uint256 takerQuoteFilled;
        uint256 makerFeePaid;
        uint256 takerFeePaid;
        uint256 prevOrderId;
        uint256 nextOrderId;
        uint16 makerFeeBps;
        uint16 takerFeeBps;
        Side side;
        OrderStatus status;
        bool resting;
    }

    struct PriceLevel {
        uint256 headOrderId;
        uint256 tailOrderId;
        uint256 totalBaseAmount;
        uint64 orderCount;
    }

    mapping(address token => TokenConfig config) public tokenConfigs;
    mapping(bytes32 marketId => Market config) private _markets;
    mapping(address account => mapping(address token => uint256 amount)) public availableBalances;
    mapping(address account => mapping(address token => uint256 amount)) public lockedBalances;

    mapping(uint256 orderId => Order order) private _orders;
    mapping(bytes32 marketId => mapping(Side side => mapping(uint128 price => PriceLevel level)))
        private _priceLevels;
    mapping(bytes32 marketId => mapping(Side side => TickbookPriceTree.Tree tree))
        private _priceTrees;

    bytes32[] private _marketIds;
    address public feeRecipient;
    uint256 public nextOrderId = 1;

    error ZeroAddress();
    error InvalidToken();
    error UnsupportedTokenDecimals();
    error TokenNotEnabled(address token);
    error InvalidAmount();
    error UnsupportedTokenBehaviour();
    error InsufficientAvailableBalance();
    error InsufficientLockedBalance();
    error InvalidMarket();
    error MarketAlreadyExists();
    error InvalidMarketParameters();
    error MarketFeeTooHigh();
    error MarketDisabled();
    error InvalidOrder();
    error OrderNotFound();
    error OrderNotOpen();
    error NotOrderOwner();
    error EmptyBatch();
    error BatchTooLarge();
    error MatchingLimitExceeded();
    error InvalidDepth();
    error DepthTooLarge();
    error BookInvariantViolation();
    error ZeroQuoteFill();

    event TokenConfigUpdated(address indexed token, uint8 decimals, bool enabled);
    event MarketCreated(
        bytes32 indexed marketId,
        address indexed baseToken,
        address indexed quoteToken,
        uint128 priceTickX18,
        uint128 lotSize,
        uint128 minBaseAmount,
        uint128 minQuoteNotional,
        uint16 makerFeeBps,
        uint16 takerFeeBps
    );
    event MarketStatusUpdated(bytes32 indexed marketId, bool enabled);
    event MarketFeesUpdated(bytes32 indexed marketId, uint16 makerFeeBps, uint16 takerFeeBps);
    event FeeRecipientUpdated(address indexed previousRecipient, address indexed newRecipient);
    event Deposit(address indexed account, address indexed token, uint256 amount);
    event Withdrawal(address indexed account, address indexed token, uint256 amount);
    event OrderPlaced(
        uint256 indexed orderId,
        bytes32 indexed marketId,
        address indexed owner,
        Side side,
        uint128 priceX18,
        uint128 baseAmount,
        TimeInForce timeInForce
    );
    event OrderRested(uint256 indexed orderId, bytes32 indexed marketId, uint128 priceX18);
    event OrderFilled(
        uint256 indexed orderId,
        uint128 baseAmount,
        uint256 quoteAmount,
        uint128 remainingBaseAmount,
        bool maker
    );
    event OrderCancelled(
        uint256 indexed orderId,
        address indexed owner,
        uint128 cancelledBaseAmount,
        CancelReason reason
    );
    event OrderStatusUpdated(uint256 indexed orderId, OrderStatus status);
    event Trade(
        bytes32 indexed marketId,
        uint256 indexed makerOrderId,
        uint256 indexed takerOrderId,
        address maker,
        address taker,
        uint256 buyOrderId,
        uint256 sellOrderId,
        uint128 priceX18,
        uint128 baseAmount,
        uint256 quoteAmount
    );
    event FeeAccrued(bytes32 indexed marketId, address indexed account, uint256 amount);

    constructor(address initialOwner) Ownable(initialOwner) {
        if (initialOwner == address(0)) revert ZeroAddress();
        feeRecipient = initialOwner;
    }

    /// @notice Allow or disallow a token for new deposits and market listings.
    /// @dev Decimals are explicitly configured by the administrator; token metadata is not trusted.
    function setTokenConfig(address token, uint8 decimals_, bool enabled) external onlyOwner {
        if (token == address(0) || token.code.length == 0) revert InvalidToken();
        if (decimals_ > MAX_TOKEN_DECIMALS) revert UnsupportedTokenDecimals();

        tokenConfigs[token] = TokenConfig({decimals: decimals_, enabled: enabled});
        emit TokenConfigUpdated(token, decimals_, enabled);
    }

    /// @notice Create a spot market with an explicit base/quote direction.
    function createMarket(
        address baseToken,
        address quoteToken,
        uint128 priceTickX18,
        uint128 lotSize,
        uint128 minBaseAmount,
        uint128 minQuoteNotional,
        uint16 makerFeeBps,
        uint16 takerFeeBps
    ) external onlyOwner returns (bytes32 marketId) {
        if (baseToken == address(0) || quoteToken == address(0) || baseToken == quoteToken) {
            revert InvalidMarketParameters();
        }

        TokenConfig memory baseConfig = tokenConfigs[baseToken];
        TokenConfig memory quoteConfig = tokenConfigs[quoteToken];
        if (!baseConfig.enabled) revert TokenNotEnabled(baseToken);
        if (!quoteConfig.enabled) revert TokenNotEnabled(quoteToken);

        if (
            priceTickX18 == 0 || lotSize == 0 || minBaseAmount == 0 || minQuoteNotional == 0
                || minBaseAmount % lotSize != 0
        ) {
            revert InvalidMarketParameters();
        }
        if (makerFeeBps > MAX_FEE_BPS || takerFeeBps > MAX_FEE_BPS) {
            revert MarketFeeTooHigh();
        }

        marketId = keccak256(abi.encode(baseToken, quoteToken));
        if (_markets[marketId].baseToken != address(0)) revert MarketAlreadyExists();

        _markets[marketId] = Market({
            baseToken: baseToken,
            quoteToken: quoteToken,
            baseDecimals: baseConfig.decimals,
            quoteDecimals: quoteConfig.decimals,
            priceTickX18: priceTickX18,
            lotSize: lotSize,
            minBaseAmount: minBaseAmount,
            minQuoteNotional: minQuoteNotional,
            makerFeeBps: makerFeeBps,
            takerFeeBps: takerFeeBps,
            enabled: true
        });
        _marketIds.push(marketId);

        emit MarketCreated(
            marketId,
            baseToken,
            quoteToken,
            priceTickX18,
            lotSize,
            minBaseAmount,
            minQuoteNotional,
            makerFeeBps,
            takerFeeBps
        );
    }

    function getMarket(bytes32 marketId) external view returns (Market memory config) {
        config = _markets[marketId];
        if (config.baseToken == address(0)) revert InvalidMarket();
    }

    function marketCount() external view returns (uint256) {
        return _marketIds.length;
    }

    function marketIdAt(uint256 index) external view returns (bytes32) {
        return _marketIds[index];
    }

    /// @notice Enable or disable new order placement in a market.
    /// @dev Existing orders remain cancellable when a market is disabled.
    function setMarketStatus(bytes32 marketId, bool enabled) external onlyOwner {
        Market storage config = _markets[marketId];
        if (config.baseToken == address(0)) revert InvalidMarket();

        config.enabled = enabled;
        emit MarketStatusUpdated(marketId, enabled);
    }

    /// @notice Update fee rates for new orders. Existing orders retain their fee snapshots.
    function setMarketFees(bytes32 marketId, uint16 makerFeeBps, uint16 takerFeeBps)
        external
        onlyOwner
    {
        Market storage config = _markets[marketId];
        if (config.baseToken == address(0)) revert InvalidMarket();
        if (makerFeeBps > MAX_FEE_BPS || takerFeeBps > MAX_FEE_BPS) {
            revert MarketFeeTooHigh();
        }

        config.makerFeeBps = makerFeeBps;
        config.takerFeeBps = takerFeeBps;
        emit MarketFeesUpdated(marketId, makerFeeBps, takerFeeBps);
    }

    function setFeeRecipient(address newRecipient) external onlyOwner {
        if (newRecipient == address(0)) revert ZeroAddress();

        address previousRecipient = feeRecipient;
        feeRecipient = newRecipient;
        emit FeeRecipientUpdated(previousRecipient, newRecipient);
    }

    function deposit(address token, uint256 amount) external nonReentrant whenNotPaused {
        if (amount == 0) revert InvalidAmount();

        TokenConfig memory config = tokenConfigs[token];
        if (!config.enabled) revert TokenNotEnabled(token);

        IERC20 asset = IERC20(token);
        uint256 balanceBefore = asset.balanceOf(address(this));
        asset.safeTransferFrom(msg.sender, address(this), amount);
        uint256 balanceAfter = asset.balanceOf(address(this));

        if (balanceAfter < balanceBefore || balanceAfter - balanceBefore != amount) {
            revert UnsupportedTokenBehaviour();
        }

        availableBalances[msg.sender][token] += amount;
        emit Deposit(msg.sender, token, amount);
    }

    /// @notice Withdraw available funds. This remains available during an emergency pause.
    function withdraw(address token, uint256 amount) external nonReentrant {
        if (amount == 0) revert InvalidAmount();

        uint256 available = availableBalances[msg.sender][token];
        if (available < amount) revert InsufficientAvailableBalance();

        availableBalances[msg.sender][token] = available - amount;
        IERC20(token).safeTransfer(msg.sender, amount);

        emit Withdrawal(msg.sender, token, amount);
    }

    function pauseTrading() external onlyOwner {
        _pause();
    }

    function unpauseTrading() external onlyOwner {
        _unpause();
    }

    /// @notice Place one GTC or IOC limit order.
    function placeLimitOrder(
        bytes32 marketId,
        Side side,
        uint128 priceX18,
        uint128 baseAmount,
        TimeInForce timeInForce
    ) external nonReentrant whenNotPaused returns (uint256 orderId) {
        OrderRequest memory request = OrderRequest({
            marketId: marketId,
            side: side,
            priceX18: priceX18,
            baseAmount: baseAmount,
            timeInForce: timeInForce
        });
        return _placeLimitOrder(request, msg.sender);
    }

    /// @notice Place a bounded batch of orders atomically and in the supplied order.
    function placeLimitOrders(OrderRequest[] calldata requests)
        external
        nonReentrant
        whenNotPaused
        returns (uint256[] memory orderIds)
    {
        if (requests.length == 0) revert EmptyBatch();
        if (requests.length > MAX_BATCH_ORDERS) revert BatchTooLarge();

        orderIds = new uint256[](requests.length);
        for (uint256 i; i < requests.length; ++i) {
            OrderRequest memory request = requests[i];
            orderIds[i] = _placeLimitOrder(request, msg.sender);
        }
    }

    /// @notice Cancel a resting order and release all of its remaining escrow.
    function cancelOrder(uint256 orderId) external nonReentrant {
        Order storage order = _orders[orderId];
        if (order.owner == address(0)) revert OrderNotFound();
        if (order.owner != msg.sender) revert NotOrderOwner();
        if (order.status != OrderStatus.Open || !order.resting) revert OrderNotOpen();

        uint128 cancelledAmount = order.remainingBaseAmount;
        PriceLevel storage level =
            _priceLevels[order.marketId][order.side][order.priceX18];
        level.totalBaseAmount -= cancelledAmount;

        _unlinkRestingOrder(orderId);
        _releaseOrderRemainder(order);
        order.remainingBaseAmount = 0;
        order.status = OrderStatus.Cancelled;

        emit OrderCancelled(orderId, order.owner, cancelledAmount, CancelReason.User);
        emit OrderStatusUpdated(orderId, OrderStatus.Cancelled);
    }

    function getOrder(uint256 orderId) external view returns (Order memory order) {
        order = _orders[orderId];
        if (order.owner == address(0)) revert OrderNotFound();
    }

    function getBestPrice(bytes32 marketId, Side side)
        external
        view
        returns (bool exists, uint128 priceX18, uint256 totalBaseAmount, uint64 orderCount)
    {
        if (_markets[marketId].baseToken == address(0)) revert InvalidMarket();

        TickbookPriceTree.Tree storage tree = _priceTrees[marketId][side];
        priceX18 = side == Side.Buy ? tree.last() : tree.first();
        if (priceX18 == 0) return (false, 0, 0, 0);

        PriceLevel storage level = _priceLevels[marketId][side][priceX18];
        return (true, priceX18, level.totalBaseAmount, level.orderCount);
    }

    function getPriceLevel(bytes32 marketId, Side side, uint128 priceX18)
        external
        view
        returns (
            uint256 headOrderId,
            uint256 tailOrderId,
            uint256 totalBaseAmount,
            uint64 orderCount
        )
    {
        if (_markets[marketId].baseToken == address(0)) revert InvalidMarket();
        PriceLevel storage level = _priceLevels[marketId][side][priceX18];
        return (
            level.headOrderId,
            level.tailOrderId,
            level.totalBaseAmount,
            level.orderCount
        );
    }


    /// @notice Return bounded aggregated depth, best price first for the selected side.
    /// @dev Bids are returned highest-to-lowest; asks are returned lowest-to-highest.
    function getDepth(bytes32 marketId, Side side, uint8 maxLevels)
        external
        view
        returns (
            uint128[] memory prices,
            uint256[] memory totalBaseAmounts,
            uint64[] memory orderCounts,
            uint8 levelsReturned
        )
    {
        if (_markets[marketId].baseToken == address(0)) revert InvalidMarket();
        if (maxLevels == 0) revert InvalidDepth();
        if (maxLevels > MAX_DEPTH_LEVELS) revert DepthTooLarge();

        prices = new uint128[](maxLevels);
        totalBaseAmounts = new uint256[](maxLevels);
        orderCounts = new uint64[](maxLevels);

        TickbookPriceTree.Tree storage tree = _priceTrees[marketId][side];
        uint128 cursor = side == Side.Buy ? tree.last() : tree.first();

        while (cursor != 0 && levelsReturned < maxLevels) {
            PriceLevel storage level = _priceLevels[marketId][side][cursor];
            prices[levelsReturned] = cursor;
            totalBaseAmounts[levelsReturned] = level.totalBaseAmount;
            orderCounts[levelsReturned] = level.orderCount;
            ++levelsReturned;

            cursor = side == Side.Buy
                ? tree.nextLower(cursor)
                : tree.nextHigher(cursor);
        }
    }

    function _placeLimitOrder(OrderRequest memory request, address trader)
        private
        returns (uint256 orderId)
    {
        Market storage market = _markets[request.marketId];
        if (market.baseToken == address(0)) revert InvalidMarket();
        if (!market.enabled) revert MarketDisabled();

        if (
            request.baseAmount < market.minBaseAmount || request.baseAmount == 0
                || request.baseAmount % market.lotSize != 0 || request.priceX18 == 0
                || request.priceX18 % market.priceTickX18 != 0
        ) {
            revert InvalidOrder();
        }

        uint256 quoteAtLimit = Math.mulDiv(request.baseAmount, request.priceX18, WAD);
        uint256 quoteAtOneLot = Math.mulDiv(market.lotSize, request.priceX18, WAD);
        if (quoteAtLimit < market.minQuoteNotional || quoteAtOneLot == 0) {
            revert InvalidOrder();
        }

        orderId = nextOrderId++;
        Order storage order = _orders[orderId];
        order.owner = trader;
        order.marketId = request.marketId;
        order.priceX18 = request.priceX18;
        order.originalBaseAmount = request.baseAmount;
        order.remainingBaseAmount = request.baseAmount;
        order.makerFeeBps = market.makerFeeBps;
        order.takerFeeBps = market.takerFeeBps;
        order.side = request.side;
        order.status = OrderStatus.Open;

        if (request.side == Side.Sell) {
            if (availableBalances[trader][market.baseToken] < request.baseAmount) {
                revert InsufficientAvailableBalance();
            }
            availableBalances[trader][market.baseToken] -= request.baseAmount;
            lockedBalances[trader][market.baseToken] += request.baseAmount;
            order.lockedBaseRemaining = request.baseAmount;
        } else {
            uint16 maxFeeBps = _maxFee(order);
            uint256 reserve = _quoteReserve(request.baseAmount, request.priceX18, maxFeeBps);
            if (availableBalances[trader][market.quoteToken] < reserve) {
                revert InsufficientAvailableBalance();
            }
            availableBalances[trader][market.quoteToken] -= reserve;
            lockedBalances[trader][market.quoteToken] += reserve;
            order.lockedQuoteRemaining = reserve;
            order.roundingBufferRemaining = _quoteRoundingBuffer(maxFeeBps);
        }

        emit OrderPlaced(
            orderId,
            request.marketId,
            trader,
            request.side,
            request.priceX18,
            request.baseAmount,
            request.timeInForce
        );

        _matchIncomingOrder(orderId);

        if (order.status == OrderStatus.Cancelled) {
            return orderId;
        }

        if (order.remainingBaseAmount == 0) {
            order.status = OrderStatus.Filled;
            _releaseOrderRemainder(order);
            emit OrderStatusUpdated(orderId, OrderStatus.Filled);
            return orderId;
        }

        if (request.timeInForce == TimeInForce.IOC) {
            _cancelIncomingRemainder(orderId, CancelReason.ImmediateOrCancel);
            return orderId;
        }

        // Never rest an order that still crosses the opposite book. If the
        // per-order match bound was reached, reverting keeps the book uncrossed.
        if (_wouldCross(order)) revert MatchingLimitExceeded();

        _enqueueOrder(orderId);
        return orderId;
    }

    function _matchIncomingOrder(uint256 incomingOrderId) private {
        Order storage incoming = _orders[incomingOrderId];
        uint256 matches = 0;

        while (
            incoming.remainingBaseAmount != 0 && matches < MAX_MATCHES_PER_ORDER
        ) {
            uint128 bestOpposite = _bestOppositePrice(incoming);
            if (bestOpposite == 0 || !_priceCrosses(incoming, bestOpposite)) {
                break;
            }

            Side restingSide = incoming.side == Side.Buy ? Side.Sell : Side.Buy;
            PriceLevel storage level =
                _priceLevels[incoming.marketId][restingSide][bestOpposite];
            uint256 makerOrderId = level.headOrderId;
            if (makerOrderId == 0) revert BookInvariantViolation();

            Order storage maker = _orders[makerOrderId];
            if (
                !maker.resting || maker.status != OrderStatus.Open
                    || maker.remainingBaseAmount == 0 || maker.marketId != incoming.marketId
                    || maker.side == incoming.side || maker.priceX18 != bestOpposite
            ) {
                revert BookInvariantViolation();
            }
            if (maker.owner == incoming.owner) {
                _cancelIncomingRemainder(
                    incomingOrderId, CancelReason.SelfTradePrevention
                );
                return;
            }

            uint128 fillAmount = incoming.remainingBaseAmount < maker.remainingBaseAmount
                ? incoming.remainingBaseAmount
                : maker.remainingBaseAmount;

            _executeTrade(incomingOrderId, makerOrderId, fillAmount, bestOpposite);
            ++matches;
        }
    }

    function _executeTrade(
        uint256 takerOrderId,
        uint256 makerOrderId,
        uint128 fillAmount,
        uint128 executionPrice
    ) private {
        Order storage taker = _orders[takerOrderId];
        Order storage maker = _orders[makerOrderId];
        if (
            !maker.resting || maker.status != OrderStatus.Open
                || maker.marketId != taker.marketId || maker.side == taker.side
        ) {
            revert BookInvariantViolation();
        }
        bool buyIsMaker = maker.side == Side.Buy;
        bool sellIsMaker = maker.side == Side.Sell;
        uint256 buyOrderId = buyIsMaker ? makerOrderId : takerOrderId;
        uint256 sellOrderId = sellIsMaker ? makerOrderId : takerOrderId;
        Order storage buyOrder = _orders[buyOrderId];
        Order storage sellOrder = _orders[sellOrderId];
        Market storage market = _markets[taker.marketId];

        uint256 quoteAmount = Math.mulDiv(fillAmount, executionPrice, WAD);
        if (quoteAmount == 0) revert ZeroQuoteFill();

        uint256 buyerFee = _accrueFee(buyOrder, quoteAmount, buyIsMaker);
        uint256 sellerFee = _accrueFee(sellOrder, quoteAmount, sellIsMaker);

        uint128 newBuyerRemaining = buyOrder.remainingBaseAmount - fillAmount;
        _settleBuyerReserve(
            buyOrder, market.quoteToken, newBuyerRemaining, quoteAmount + buyerFee
        );

        if (sellOrder.lockedBaseRemaining < fillAmount) {
            revert InsufficientLockedBalance();
        }
        sellOrder.lockedBaseRemaining -= fillAmount;
        lockedBalances[sellOrder.owner][market.baseToken] -= fillAmount;

        buyOrder.remainingBaseAmount = newBuyerRemaining;
        sellOrder.remainingBaseAmount -= fillAmount;
        buyOrder.executedBaseAmount += fillAmount;
        sellOrder.executedBaseAmount += fillAmount;
        buyOrder.executedQuoteAmount += quoteAmount;
        sellOrder.executedQuoteAmount += quoteAmount;

        PriceLevel storage makerLevel =
            _priceLevels[maker.marketId][maker.side][maker.priceX18];
        makerLevel.totalBaseAmount -= fillAmount;

        availableBalances[buyOrder.owner][market.baseToken] += fillAmount;
        availableBalances[sellOrder.owner][market.quoteToken] += quoteAmount - sellerFee;

        uint256 totalFees = buyerFee + sellerFee;
        if (totalFees != 0) {
            availableBalances[feeRecipient][market.quoteToken] += totalFees;
            emit FeeAccrued(taker.marketId, feeRecipient, totalFees);
        }

        emit OrderFilled(
            makerOrderId,
            fillAmount,
            quoteAmount,
            maker.remainingBaseAmount,
            true
        );
        emit OrderFilled(
            takerOrderId,
            fillAmount,
            quoteAmount,
            taker.remainingBaseAmount,
            false
        );
        emit Trade(
            taker.marketId,
            makerOrderId,
            takerOrderId,
            maker.owner,
            taker.owner,
            buyOrderId,
            sellOrderId,
            executionPrice,
            fillAmount,
            quoteAmount
        );

        if (maker.remainingBaseAmount == 0) {
            _unlinkRestingOrder(makerOrderId);
            maker.status = OrderStatus.Filled;
            _releaseOrderRemainder(maker);
            emit OrderStatusUpdated(makerOrderId, OrderStatus.Filled);
        }
    }

    function _settleBuyerReserve(
        Order storage buyer,
        address quoteToken,
        uint128 remainingAfterFill,
        uint256 actualCost
    ) private {
        uint256 oldLocked = buyer.lockedQuoteRemaining;
        if (oldLocked < actualCost) revert InsufficientLockedBalance();

        uint256 newLocked = oldLocked - actualCost;
        uint256 requiredBaseReserve =
            _quoteReserveBase(remainingAfterFill, buyer.priceX18, _maxFee(buyer));
        uint256 bufferRemaining = remainingAfterFill == 0
            ? 0
            : buyer.roundingBufferRemaining;
        uint256 requiredForRemainder = requiredBaseReserve + bufferRemaining;

        // Fee rounding is accumulated separately for maker and taker fills.
        // Consume the small per-order buffer only if those two rounded buckets
        // require more than the remaining base reserve.
        if (newLocked < requiredForRemainder) {
            uint256 shortfall = requiredForRemainder - newLocked;
            if (shortfall > bufferRemaining) revert InsufficientLockedBalance();
            bufferRemaining -= shortfall;
            requiredForRemainder -= shortfall;
        }

        uint256 refund = newLocked - requiredForRemainder;
        buyer.roundingBufferRemaining = bufferRemaining;
        buyer.lockedQuoteRemaining = requiredForRemainder;
        lockedBalances[buyer.owner][quoteToken] -= actualCost + refund;
        if (refund != 0) {
            availableBalances[buyer.owner][quoteToken] += refund;
        }
    }

    function _accrueFee(Order storage order, uint256 quoteAmount, bool makerRole)
        private
        returns (uint256 fee)
    {
        uint256 previousQuote;
        uint256 nextQuote;
        uint16 feeRate;

        if (makerRole) {
            previousQuote = order.makerQuoteFilled;
            nextQuote = previousQuote + quoteAmount;
            feeRate = order.makerFeeBps;
            order.makerQuoteFilled = nextQuote;
            fee = _mulDivUp(nextQuote, feeRate, BPS)
                - _mulDivUp(previousQuote, feeRate, BPS);
            order.makerFeePaid += fee;
        } else {
            previousQuote = order.takerQuoteFilled;
            nextQuote = previousQuote + quoteAmount;
            feeRate = order.takerFeeBps;
            order.takerQuoteFilled = nextQuote;
            fee = _mulDivUp(nextQuote, feeRate, BPS)
                - _mulDivUp(previousQuote, feeRate, BPS);
            order.takerFeePaid += fee;
        }
    }

    function _quoteReserve(uint128 baseAmount, uint128 priceX18, uint16 maxFeeBps)
        private
        pure
        returns (uint256)
    {
        return _quoteReserveBase(baseAmount, priceX18, maxFeeBps)
            + _quoteRoundingBuffer(maxFeeBps);
    }

    function _quoteReserveBase(uint128 baseAmount, uint128 priceX18, uint16 maxFeeBps)
        private
        pure
        returns (uint256)
    {
        if (baseAmount == 0) return 0;
        uint256 notional = _mulDivUp(baseAmount, priceX18, WAD);
        uint256 feeReserve = _mulDivUp(notional, maxFeeBps, BPS);
        return notional + feeReserve;
    }

    function _quoteRoundingBuffer(uint16 maxFeeBps) private pure returns (uint256) {
        return maxFeeBps == 0 ? 0 : FEE_ROUNDING_BUFFER;
    }

    function _maxFee(Order storage order) private view returns (uint16) {
        return order.makerFeeBps > order.takerFeeBps
            ? order.makerFeeBps
            : order.takerFeeBps;
    }

    function _releaseOrderRemainder(Order storage order) private {
        if (order.side == Side.Buy) {
            uint256 amount = order.lockedQuoteRemaining;
            if (amount != 0) {
                address quoteToken = _markets[order.marketId].quoteToken;
                order.lockedQuoteRemaining = 0;
                order.roundingBufferRemaining = 0;
                lockedBalances[order.owner][quoteToken] -= amount;
                availableBalances[order.owner][quoteToken] += amount;
            }
        } else {
            uint256 amount = order.lockedBaseRemaining;
            if (amount != 0) {
                address baseToken = _markets[order.marketId].baseToken;
                order.lockedBaseRemaining = 0;
                lockedBalances[order.owner][baseToken] -= amount;
                availableBalances[order.owner][baseToken] += amount;
            }
        }
    }

    function _cancelIncomingRemainder(uint256 orderId, CancelReason reason) private {
        Order storage order = _orders[orderId];
        uint128 cancelledAmount = order.remainingBaseAmount;
        _releaseOrderRemainder(order);
        order.remainingBaseAmount = 0;
        order.status = OrderStatus.Cancelled;

        emit OrderCancelled(orderId, order.owner, cancelledAmount, reason);
        emit OrderStatusUpdated(orderId, OrderStatus.Cancelled);
    }

    function _enqueueOrder(uint256 orderId) private {
        Order storage order = _orders[orderId];
        PriceLevel storage level =
            _priceLevels[order.marketId][order.side][order.priceX18];

        if (level.orderCount == 0) {
            _priceTrees[order.marketId][order.side].insert(order.priceX18);
        }

        if (level.tailOrderId == 0) {
            level.headOrderId = orderId;
        } else {
            _orders[level.tailOrderId].nextOrderId = orderId;
            order.prevOrderId = level.tailOrderId;
        }

        level.tailOrderId = orderId;
        level.totalBaseAmount += order.remainingBaseAmount;
        ++level.orderCount;
        order.resting = true;

        emit OrderRested(orderId, order.marketId, order.priceX18);
    }

    function _unlinkRestingOrder(uint256 orderId) private {
        Order storage order = _orders[orderId];
        PriceLevel storage level =
            _priceLevels[order.marketId][order.side][order.priceX18];

        uint256 previousId = order.prevOrderId;
        uint256 nextId = order.nextOrderId;

        if (previousId == 0) {
            level.headOrderId = nextId;
        } else {
            _orders[previousId].nextOrderId = nextId;
        }

        if (nextId == 0) {
            level.tailOrderId = previousId;
        } else {
            _orders[nextId].prevOrderId = previousId;
        }

        order.prevOrderId = 0;
        order.nextOrderId = 0;
        order.resting = false;
        --level.orderCount;

        if (level.orderCount == 0) {
            delete _priceLevels[order.marketId][order.side][order.priceX18];
            _priceTrees[order.marketId][order.side].remove(order.priceX18);
        }
    }

    function _bestOppositePrice(Order storage order) private view returns (uint128) {
        if (order.side == Side.Buy) {
            return _priceTrees[order.marketId][Side.Sell].first();
        }
        return _priceTrees[order.marketId][Side.Buy].last();
    }

    function _priceCrosses(Order storage incoming, uint128 restingPrice)
        private
        view
        returns (bool)
    {
        return incoming.side == Side.Buy
            ? restingPrice <= incoming.priceX18
            : restingPrice >= incoming.priceX18;
    }

    function _wouldCross(Order storage incoming) private view returns (bool) {
        uint128 bestOpposite = _bestOppositePrice(incoming);
        return bestOpposite != 0 && _priceCrosses(incoming, bestOpposite);
    }

    function _mulDivUp(uint256 x, uint256 y, uint256 denominator)
        private
        pure
        returns (uint256 result)
    {
        result = Math.mulDiv(x, y, denominator);
        if (mulmod(x, y, denominator) != 0) {
            ++result;
        }
    }
}
