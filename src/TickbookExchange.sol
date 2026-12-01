// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TickbookExchange
/// @notice Initial market-registry and ERC-20 balance-ledger foundation for Tickbook.
/// @dev Order-book storage and matching are introduced in subsequent implementation steps.
contract TickbookExchange is Ownable2Step, ReentrancyGuard, Pausable {
    using SafeERC20 for IERC20;

    uint256 public constant BPS = 10_000;
    uint16 public constant MAX_FEE_BPS = 100;
    uint8 public constant MAX_TOKEN_DECIMALS = 18;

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

    mapping(address token => TokenConfig config) public tokenConfigs;
    mapping(bytes32 marketId => Market config) private _markets;
    mapping(address account => mapping(address token => uint256 amount)) public availableBalances;

    bytes32[] private _marketIds;
    address public feeRecipient;

    error ZeroAddress();
    error InvalidToken();
    error UnsupportedTokenDecimals();
    error TokenNotEnabled(address token);
    error InvalidAmount();
    error UnsupportedTokenBehaviour();
    error InsufficientAvailableBalance();
    error InvalidMarket();
    error MarketAlreadyExists();
    error InvalidMarketParameters();
    error MarketFeeTooHigh();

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

    constructor(address initialOwner) Ownable(initialOwner) {
        if (initialOwner == address(0)) revert ZeroAddress();
        feeRecipient = initialOwner;
    }

    /// @notice Allow or disallow a token for new deposits and market listings.
    /// @dev Decimals are explicitly configured by the administrator; no token metadata call is trusted.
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

    /// @notice Return the complete configuration for a known market.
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

    /// @notice Enable or disable new trading in a market.
    /// @dev Disabling a market must not prevent users from cancelling orders or withdrawing.
    function setMarketStatus(bytes32 marketId, bool enabled) external onlyOwner {
        Market storage config = _markets[marketId];
        if (config.baseToken == address(0)) revert InvalidMarket();

        config.enabled = enabled;
        emit MarketStatusUpdated(marketId, enabled);
    }

    /// @notice Update fee rates for subsequently accepted orders.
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

    /// @notice Deposit an approved ERC-20 token into the internal balance ledger.
    /// @dev Exact balance-delta checking rejects fee-on-transfer token behaviour.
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

    /// @notice Withdraw available funds. Withdrawals remain enabled while trading is paused.
    function withdraw(address token, uint256 amount) external nonReentrant {
        if (amount == 0) revert InvalidAmount();

        uint256 available = availableBalances[msg.sender][token];
        if (available < amount) revert InsufficientAvailableBalance();

        availableBalances[msg.sender][token] = available - amount;
        IERC20(token).safeTransfer(msg.sender, amount);

        emit Withdrawal(msg.sender, token, amount);
    }

    /// @notice Emergency pause for deposits and future risk-increasing trading actions.
    function pauseTrading() external onlyOwner {
        _pause();
    }

    function unpauseTrading() external onlyOwner {
        _unpause();
    }
}
