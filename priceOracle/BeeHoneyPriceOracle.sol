// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {AutomationCompatibleInterface} from "./interfaces/AutomationCompatibleInterface.sol";
import {AggregatorV3Interface} from "./interfaces/AggregatorV3Interface.sol";
import {IPancakeV3Pool} from "./interfaces/IPancakeV3Pool.sol";
import {IPancakePair} from "./interfaces/IPancakePair.sol";
import {IERC20MetadataMinimal} from "./interfaces/IERC20MetadataMinimal.sol";
import {FullMath} from "./libraries/FullMath.sol";
import {TickMath} from "./libraries/TickMath.sol";
import {UniswapV2OracleLibrary} from "./libraries/UniswapV2OracleLibrary.sol";

/**
 * @title BeeHoneyPriceOracle
 * @notice 24h USD TWAP for BEE (Pancake V3 BEE/WBNB) and HONEY (Pancake V2 HONEY/BEE),
 *         composed with Chainlink BNB/USD. V2 checkpoints are refreshed hourly via
 *         Chainlink Automation (or permissionless updateV2Checkpoint).
 */
contract BeeHoneyPriceOracle is Ownable, AutomationCompatibleInterface {
    uint8 public constant RING_SIZE = 25;
    uint256 public constant PRICE_SCALE = 1e18;
    uint32 public constant TWAP_WINDOW = 86_400; // 24h
    uint32 public constant UPDATE_INTERVAL = 3_600; // 1h
    /// @dev Max age of the oldest V2 checkpoint used for HONEY TWAP (window + 1h tolerance).
    uint32 public constant MAX_TWAP_SPAN = TWAP_WINDOW + UPDATE_INTERVAL;
    uint32 public constant MAX_V2_STALE = 2 hours;
    uint32 public constant MAX_CHAINLINK_STALE = 1 hours;

    struct Checkpoint {
        uint32 timestamp;
        uint256 price0Cumulative;
        uint256 price1Cumulative;
    }

    IPancakeV3Pool public immutable v3Pool;
    IPancakePair public immutable v2Pair;
    AggregatorV3Interface public immutable bnbUsdFeed;

    address public immutable bee;
    address public immutable honey;
    address public immutable wbnb;

    bool public immutable beeIsToken0V3;
    bool public immutable honeyIsToken0V2;

    uint8 public immutable beeDecimals;
    uint8 public immutable honeyDecimals;
    uint8 public immutable wbnbDecimals;

    Checkpoint[RING_SIZE] public checkpoints;
    uint8 public checkpointIndex;
    uint8 public checkpointCount;
    uint32 public lastCheckpointTime;

    address public s_forwarderAddress;

    error InvalidAddress();
    error InvalidTokenMatch();
    error UpdateTooSoon();
    error UnauthorizedForwarder();
    error StaleV2();
    error StaleBnbUsd();
    error V3TwapUnavailable();
    error V2TwapWarmup();
    error AveragingWindowTooLong();
    error ZeroPrice();

    event V2CheckpointUpdated(
        uint8 indexed index,
        uint32 timestamp,
        uint256 price0Cumulative,
        uint256 price1Cumulative
    );
    event ForwarderUpdated(address indexed forwarder);

    constructor(
        address v3Pool_,
        address v2Pair_,
        address bnbUsdFeed_,
        address bee_,
        address honey_,
        address wbnb_
    ) Ownable(msg.sender) {
        if (
            v3Pool_ == address(0) ||
            v2Pair_ == address(0) ||
            bnbUsdFeed_ == address(0) ||
            bee_ == address(0) ||
            honey_ == address(0) ||
            wbnb_ == address(0)
        ) revert InvalidAddress();

        v3Pool = IPancakeV3Pool(v3Pool_);
        v2Pair = IPancakePair(v2Pair_);
        bnbUsdFeed = AggregatorV3Interface(bnbUsdFeed_);
        bee = bee_;
        honey = honey_;
        wbnb = wbnb_;

        address v3t0 = IPancakeV3Pool(v3Pool_).token0();
        address v3t1 = IPancakeV3Pool(v3Pool_).token1();
        if (
            !((v3t0 == bee_ && v3t1 == wbnb_) ||
                (v3t0 == wbnb_ && v3t1 == bee_))
        ) revert InvalidTokenMatch();
        beeIsToken0V3 = v3t0 == bee_;

        address v2t0 = IPancakePair(v2Pair_).token0();
        address v2t1 = IPancakePair(v2Pair_).token1();
        if (
            !((v2t0 == honey_ && v2t1 == bee_) ||
                (v2t0 == bee_ && v2t1 == honey_))
        ) revert InvalidTokenMatch();
        honeyIsToken0V2 = v2t0 == honey_;

        beeDecimals = IERC20MetadataMinimal(bee_).decimals();
        honeyDecimals = IERC20MetadataMinimal(honey_).decimals();
        wbnbDecimals = IERC20MetadataMinimal(wbnb_).decimals();

        _writeCheckpoint();
    }

    /// @notice Backwards-compatible views for the hardcoded windows.
    function twapWindow() external pure returns (uint32) {
        return TWAP_WINDOW;
    }

    function updateInterval() external pure returns (uint32) {
        return UPDATE_INTERVAL;
    }

    function maxV2Stale() external pure returns (uint32) {
        return MAX_V2_STALE;
    }

    function maxTwapSpan() external pure returns (uint32) {
        return MAX_TWAP_SPAN;
    }

    function maxChainlinkStale() external pure returns (uint32) {
        return MAX_CHAINLINK_STALE;
    }

    // -------------------------------------------------------------------------
    // Owner
    // -------------------------------------------------------------------------

    function setForwarderAddress(address forwarderAddress) external onlyOwner {
        if (forwarderAddress == address(0)) revert InvalidAddress();
        s_forwarderAddress = forwarderAddress;
        emit ForwarderUpdated(forwarderAddress);
    }

    // -------------------------------------------------------------------------
    // Chainlink Automation
    // -------------------------------------------------------------------------

    function checkUpkeep(
        bytes calldata /* checkData */
    )
        external
        view
        override
        returns (bool upkeepNeeded, bytes memory performData)
    {
        upkeepNeeded =
            block.timestamp >= uint256(lastCheckpointTime) + UPDATE_INTERVAL;
        performData = bytes("");
    }

    function performUpkeep(bytes calldata /* performData */) external override {
        if (msg.sender != s_forwarderAddress) revert UnauthorizedForwarder();
        updateV2Checkpoint();
    }

    /// @notice Permissionless V2 checkpoint poke (interval-gated). Backup if Automation lags.
    function updateV2Checkpoint() public {
        if (block.timestamp < uint256(lastCheckpointTime) + UPDATE_INTERVAL) {
            revert UpdateTooSoon();
        }
        _writeCheckpoint();
    }

    // -------------------------------------------------------------------------
    // Consumer API
    // -------------------------------------------------------------------------

    /// @notice USD (1e18) price of 1 whole BNB (Chainlink, stale-checked)
    function getBnbUsdPrice() public view returns (uint256) {
        uint256 price = _bnbUsd1e18();
        if (price == 0) revert ZeroPrice();
        return price;
    }

    /// @notice USD (1e18) price of 1 whole BEE
    function getBeeUsdPrice() public view returns (uint256) {
        uint256 beeBnb = _beeBnbTwap1e18();
        uint256 bnbUsd = getBnbUsdPrice();
        uint256 price = FullMath.mulDiv(beeBnb, bnbUsd, PRICE_SCALE);
        if (price == 0) revert ZeroPrice();
        return price;
    }

    /// @notice Whole-token WBNB per whole-token BEE from the 24h V3 TWAP, scaled 1e18.
    /// @dev Exposes `_beeBnbTwap1e18` for ladder / consumers that need BEE/WBNB, not USD.
    function getBeeWbnbTwap1e18() external view returns (uint256) {
        uint256 price = _beeBnbTwap1e18();
        if (price == 0) revert ZeroPrice();
        return price;
    }

    /// @notice Pancake V3 BEE/WBNB pool used for the BEE TWAP leg.
    function beeWbnbV3Pool() external view returns (address) {
        return address(v3Pool);
    }

    /// @notice USD (1e18) price of 1 whole HONEY
    function getHoneyUsdPrice() public view returns (uint256) {
        _requireV2FreshAndWarm();
        uint256 honeyBee = _honeyBeeTwap1e18();
        uint256 beeUsd = getBeeUsdPrice();
        uint256 price = FullMath.mulDiv(honeyBee, beeUsd, PRICE_SCALE);
        if (price == 0) revert ZeroPrice();
        return price;
    }

    /// @notice USD (1e18) value of `bnbAmount` wei of BNB
    function consultBnbUsd(
        uint256 bnbAmount
    ) external view returns (uint256) {
        return
            FullMath.mulDiv(
                bnbAmount,
                getBnbUsdPrice(),
                10 ** uint256(wbnbDecimals)
            );
    }

    /// @notice BNB wei equivalent of `usdAmount` (18-decimal USD)
    function usdToBnb(uint256 usdAmount) external view returns (uint256) {
        return
            FullMath.mulDiv(
                usdAmount,
                10 ** uint256(wbnbDecimals),
                getBnbUsdPrice()
            );
    }

    /// @notice USD (1e18) value of `beeAmount` wei of BEE
    function consultBeeUsd(
        uint256 beeAmount
    ) external view returns (uint256) {
        return
            FullMath.mulDiv(
                beeAmount,
                getBeeUsdPrice(),
                10 ** uint256(beeDecimals)
            );
    }

    /// @notice USD (1e18) value of `honeyAmount` wei of HONEY
    function consultHoneyUsd(
        uint256 honeyAmount
    ) external view returns (uint256) {
        return
            FullMath.mulDiv(
                honeyAmount,
                getHoneyUsdPrice(),
                10 ** uint256(honeyDecimals)
            );
    }

    /// @dev HIP-46: probe HONEY/USD (also exercises BEE/USD) so ready⇔getHoneyUsdPrice succeeds.
    function isOracleReady() external view returns (bool) {
        if (!_v2Warm()) return false;
        if (block.timestamp > uint256(lastCheckpointTime) + MAX_V2_STALE) {
            return false;
        }
        if (_v2Span() > MAX_TWAP_SPAN) return false;
        try this.getHoneyUsdPrice() returns (uint256) {
            return true;
        } catch {
            return false;
        }
    }

    // -------------------------------------------------------------------------
    // Internal: V2 ring
    // -------------------------------------------------------------------------

    function _writeCheckpoint() internal {
        (
            uint256 price0Cumulative,
            uint256 price1Cumulative,
            uint32 blockTimestamp
        ) = UniswapV2OracleLibrary.currentCumulativePrices(address(v2Pair));

        checkpoints[checkpointIndex] = Checkpoint({
            timestamp: blockTimestamp,
            price0Cumulative: price0Cumulative,
            price1Cumulative: price1Cumulative
        });

        emit V2CheckpointUpdated(
            checkpointIndex,
            blockTimestamp,
            price0Cumulative,
            price1Cumulative
        );

        checkpointIndex = uint8((uint256(checkpointIndex) + 1) % RING_SIZE);
        if (checkpointCount < RING_SIZE) {
            unchecked {
                checkpointCount += 1;
            }
        }
        lastCheckpointTime = uint32(block.timestamp);
    }

    function _oldestCheckpoint()
        internal
        view
        returns (Checkpoint memory cp)
    {
        if (checkpointCount < RING_SIZE) {
            return checkpoints[0];
        }
        // Next write slot holds the oldest entry when ring is full
        return checkpoints[checkpointIndex];
    }

    /// @dev HIP-43: oldest retained checkpoint whose age is at most MAX_TWAP_SPAN
    ///      (longest legal averaging window). Falls back to ring-oldest when none qualify.
    function _twapStartCheckpoint()
        internal
        view
        returns (Checkpoint memory cp)
    {
        uint256 count = checkpointCount;
        if (count == 0) {
            return checkpoints[0];
        }

        uint256 startIdx = count < RING_SIZE
            ? 0
            : uint256(checkpointIndex);

        for (uint256 i = 0; i < count; ) {
            uint256 idx = (startIdx + i) % RING_SIZE;
            Checkpoint memory candidate = checkpoints[idx];
            uint256 age = block.timestamp - uint256(candidate.timestamp);
            if (age > 0 && age <= MAX_TWAP_SPAN) {
                return candidate;
            }
            unchecked {
                ++i;
            }
        }
        return _oldestCheckpoint();
    }

    function _v2Warm() internal view returns (bool) {
        if (checkpointCount < RING_SIZE) return false;
        // Allow one interval of tolerance vs exact TWAP_WINDOW
        return _v2Span() + UPDATE_INTERVAL >= TWAP_WINDOW;
    }

    function _v2Span() internal view returns (uint256) {
        Checkpoint memory start = _twapStartCheckpoint();
        return block.timestamp - uint256(start.timestamp);
    }

    function _requireV2FreshAndWarm() internal view {
        if (!_v2Warm()) revert V2TwapWarmup();
        if (block.timestamp > uint256(lastCheckpointTime) + MAX_V2_STALE) {
            revert StaleV2();
        }
        // HIP-12 / HIP-43: reject when no retained checkpoint yields a legal window.
        if (_v2Span() > MAX_TWAP_SPAN) revert AveragingWindowTooLong();
    }

    /// @dev HONEY priced in BEE, 1e18 scale (BEE wei-equivalent per 1 whole HONEY, adjusted for decimals)
    function _honeyBeeTwap1e18() internal view returns (uint256) {
        Checkpoint memory start = _twapStartCheckpoint();
        (
            uint256 price0Cumulative,
            uint256 price1Cumulative,
            uint32 blockTimestamp
        ) = UniswapV2OracleLibrary.currentCumulativePrices(address(v2Pair));

        uint32 timeElapsed;
        unchecked {
            timeElapsed = blockTimestamp - start.timestamp;
        }
        if (timeElapsed == 0) revert V2TwapWarmup();

        // UQ112x112 average of token1/token0 (price0) or token0/token1 (price1)
        uint256 priceCumulativeDelta;
        if (honeyIsToken0V2) {
            // price0 = bee / honey (token1/token0)
            unchecked {
                priceCumulativeDelta =
                    price0Cumulative -
                    start.price0Cumulative;
            }
        } else {
            // honey is token1: price1 = bee / honey (token0/token1)
            unchecked {
                priceCumulativeDelta =
                    price1Cumulative -
                    start.price1Cumulative;
            }
        }

        uint256 twapX112 = priceCumulativeDelta / timeElapsed;
        // Convert UQ112x112 → 1e18 human price of 1 whole honey in whole bee units,
        // then express as bee-wei per honey-whole? We want: bee per 1 honey (both whole tokens) * 1e18
        // raw = (reserve_bee / reserve_honey) in native units = twapX112 / 2^112
        // whole_bee / whole_honey = raw * 10^honeyDec / 10^beeDec
        uint256 raw1e18 = FullMath.mulDiv(twapX112, PRICE_SCALE, 1 << 112);
        if (honeyDecimals >= beeDecimals) {
            return
                raw1e18 *
                (10 ** uint256(honeyDecimals - beeDecimals));
        } else {
            return
                raw1e18 /
                (10 ** uint256(beeDecimals - honeyDecimals));
        }
    }

    // -------------------------------------------------------------------------
    // Internal: V3 + Chainlink
    // -------------------------------------------------------------------------

    function _beeBnbTwap1e18() internal view returns (uint256) {
        uint32 window = TWAP_WINDOW;
        uint32[] memory secondsAgos = new uint32[](2);
        secondsAgos[0] = window;
        secondsAgos[1] = 0;

        int56[] memory tickCumulatives;
        try v3Pool.observe(secondsAgos) returns (
            int56[] memory tc,
            uint160[] memory
        ) {
            tickCumulatives = tc;
        } catch {
            revert V3TwapUnavailable();
        }

        int56 tickDelta = tickCumulatives[1] - tickCumulatives[0];
        int56 meanTick = tickDelta / int56(uint56(window));
        // Floor toward negative infinity for negative ticks (Solidity truncates toward zero)
        if (tickDelta < 0 && (tickDelta % int56(uint56(window)) != 0)) {
            meanTick -= 1;
        }

        uint160 sqrtPriceX96 = TickMath.getSqrtRatioAtTick(int24(meanTick));

        // price token1/token0 in 1e18 (native unit ratio * 1e18)
        uint256 priceToken0InToken1 = FullMath.mulDiv(
            FullMath.mulDiv(
                uint256(sqrtPriceX96),
                uint256(sqrtPriceX96),
                1 << 96
            ),
            PRICE_SCALE,
            1 << 96
        );

        uint256 beeInWbnbNative;
        if (beeIsToken0V3) {
            // WBNB per BEE (native)
            beeInWbnbNative = priceToken0InToken1;
        } else {
            // price is BEE per WBNB; invert
            if (priceToken0InToken1 == 0) revert ZeroPrice();
            beeInWbnbNative = FullMath.mulDiv(
                PRICE_SCALE,
                PRICE_SCALE,
                priceToken0InToken1
            );
        }

        // Convert to whole-token WBNB per whole-token BEE, scaled 1e18
        // native ratio = wbnb_wei / bee_wei
        // whole ratio = native * 10^beeDec / 10^wbnbDec
        if (beeDecimals >= wbnbDecimals) {
            return
                beeInWbnbNative *
                (10 ** uint256(beeDecimals - wbnbDecimals));
        } else {
            return
                beeInWbnbNative /
                (10 ** uint256(wbnbDecimals - beeDecimals));
        }
    }

    function _bnbUsd1e18() internal view returns (uint256) {
        (
            uint80 roundId,
            int256 answer,
            ,
            uint256 updatedAt,
            uint80 answeredInRound
        ) = bnbUsdFeed.latestRoundData();

        if (
            answer <= 0 ||
            updatedAt == 0 ||
            answeredInRound < roundId ||
            block.timestamp > updatedAt + MAX_CHAINLINK_STALE
        ) revert StaleBnbUsd();

        uint8 feedDecimals = bnbUsdFeed.decimals();
        uint256 price = uint256(answer);
        if (feedDecimals == 18) return price;
        if (feedDecimals < 18) {
            return price * (10 ** uint256(18 - feedDecimals));
        }
        return price / (10 ** uint256(feedDecimals - 18));
    }
}
