// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC20Metadata} from "@openzeppelin/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";

import {HoneyWiringLock} from "../contracts/HoneyWiringLock.sol";
import {IHoneyPriceOracle} from "../contracts/interfaces/IHoneyPriceOracle.sol";
import {IPancakeV3Pool} from "../contracts/interfaces/IPancakeV3Pool.sol";
import {IPancakeV3NonfungiblePositionManager} from "../contracts/interfaces/IPancakeV3NonfungiblePositionManager.sol";
import {FullMath} from "../contracts/libraries/FullMath.sol";
import {LiquidityAmounts} from "../contracts/libraries/LiquidityAmounts.sol";
import {TickMath} from "../contracts/libraries/TickMath.sol";

/// @title BeeWbnbV3Ladder
/// @notice Permanently locks BEE as Pancake V3 single-sided limit-sell liquidity above TWAP.
/// @dev Support domain (DBL-22): only 18-decimal BEE and 18-decimal WBNB on the designated mainnet
///      BEE/WBNB V3 pool (fee tier 100 / tickSpacing 1). Bee/WBNB whole-token prices are assumed in
///      roughly `[1e-12, 1e6]`; other decimals or exotic ranges are unsupported.
///      No outbound transfers of BEE/WBNB/BNB/NFTs. Ops deposits+places; timelock owns params/rehang.
///      24h TWAP baseline comes from `IHoneyPriceOracle.getBeeWbnbTwap1e18` (same math as protocol oracle).
///      Short-window TWAP is read from the pool via `observe`.
///      Do not safeTransfer position NFTs to this contract; there is no recovery path for unsolicited NFTs
///      (same posture as TeamLockVault accidental direct transfers). Raw ERC721 transferFrom bypasses
///      `onERC721Received` and is out of scope for that guard.
///      Freeze is intentionally conservative (DBL-20 / DBL-24): counter-token fees collected from a
///      position are treated as execution evidence and may include third-party donations via the pool.
///      A band that the market reached then left without any on-chain poke may still look BEE-only.
contract BeeWbnbV3Ladder is Ownable, ReentrancyGuard, HoneyWiringLock, IERC721Receiver {
  using SafeERC20 for IERC20;

  uint16 public constant BPS_DENOM = 10_000;
  uint8 public constant MIN_TIERS = 3;
  uint8 public constant MAX_TIERS = 12;
  uint16 public constant MAX_DEVIATION_BPS = 2_000; // 20%
  uint16 public constant MAX_SHORT_DEVIATION_BPS = 500; // 5%
  uint32 public constant MAX_WAIT = 7 days;
  uint256 public constant PRICE_SCALE = 1e18;
  /// @dev Allowed dust loss on tick rounding during rehang balance checks.
  uint256 public constant DUST = 1000;
  /// @dev Min fill ratio for compound increaseLiquidity (97%).
  uint16 public constant COMPOUND_MIN_BPS = 9_700;

  struct LadderParams {
    uint8 tierCount;
    uint16 maxDeviationBps;
    uint32 waitBeforeForce;
    uint16 rehangMinBps;
    uint16 rehangMaxBps;
    uint32 rehangCooldown;
    uint32 shortTwapSeconds;
    uint16 maxShortDeviationBps;
  }

  struct Batch {
    uint64 placedAt;
    /// @dev Historical BEE minted into this batch; does not change on compound.
    uint256 beeTotal;
    uint256 twap1e18;
    uint8 tierCount;
  }

  struct PositionMeta {
    uint256 batchId;
    uint256 tokenId;
    int24 tickLower;
    int24 tickUpper;
    /// @dev Historical BEE minted into this position; does not change on compound.
    uint256 beePlaced;
    uint64 lastRehangAt;
    bool permanentlyFrozen;
  }

  IERC20 public bee;
  IERC20 public wbnb;
  IPancakeV3Pool public pool;
  IPancakeV3NonfungiblePositionManager public npm;
  IHoneyPriceOracle public oracle;
  uint24 public poolFee;
  bool public beeIsToken0;
  uint8 public beeDecimals;
  uint8 public wbnbDecimals;

  address public operator;

  LadderParams public params;
  uint16[] public lowerBps;
  uint16[] public upperBps;

  uint256 public pendingBee;
  /// @dev Timestamp of the latest `deposit` / `depositAndPlace`. Force-place waits from this instant.
  uint64 public lastDepositAt;

  uint256 public nextBatchId = 1;
  mapping(uint256 => Batch) public batches;
  /// @dev tokenId => position meta (0 tokenId means unset)
  mapping(uint256 => PositionMeta) public positionsByTokenId;
  uint256[] public allTokenIds;
  /// @dev 1-based index into `allTokenIds` for O(1) swap-and-pop (HPA-06).
  mapping(uint256 => uint256) private _allTokenIdIndexPlusOne;
  mapping(uint256 => uint256[]) public batchTokenIds;

  /// @dev Set only around `npm.mint` so `onERC721Received` accepts the callback (DBL-19).
  bool private _expectingNpmNft;

  event OperatorUpdated(address indexed previous, address indexed next);
  event WiringAddressesUpdated();
  event ParamsUpdated(
    uint8 tierCount,
    uint16 maxDeviationBps,
    uint32 waitBeforeForce,
    uint16 rehangMinBps,
    uint16 rehangMaxBps,
    uint32 rehangCooldown,
    uint32 shortTwapSeconds,
    uint16 maxShortDeviationBps
  );
  event BandMultiplesUpdated(uint16[] lowerBps, uint16[] upperBps);
  event Deposited(address indexed from, uint256 amount, uint256 pendingBee, uint64 lastDepositAt);
  event BatchPlaced(
    uint256 indexed batchId,
    uint256 beeTotal,
    uint256 twap1e18,
    uint256 shortTwap1e18,
    uint256 spot1e18,
    bool forcePlace,
    uint256[] tokenIds
  );
  event PositionRehung(
    uint256 indexed oldTokenId,
    uint256 indexed newTokenId,
    int24 tickLower,
    int24 tickUpper,
    uint256 shortTwap1e18
  );
  event RehangSkipped(uint256 indexed tokenId);
  event PositionBurned(uint256 indexed tokenId);
  event PositionFrozen(uint256 indexed tokenId);
  event FeesCompounded(
    uint256 indexed tokenId,
    uint256 collected0,
    uint256 collected1,
    uint256 used0,
    uint256 used1
  );

  error ZeroAddress();
  error Unauthorized();
  error ZeroAmount();
  error AmountTooSmallForTiers();
  error InvalidParams();
  error DeviationTooHigh();
  error ShortDeviationTooHigh();
  error DeadlineExpired();
  error TickOutOfBounds();
  error InsufficientPending();
  error PositionFrozenErr();
  error RehangCooldownActive();
  error RehangOutOfBounds();
  error BalanceDecreased();
  error InsufficientRemintConsumption();
  error NativeBnbRejected();
  error UnknownPosition();
  error WiringNotLocked();
  error OraclePoolMismatch();
  error UnexpectedNft();
  error BandFloorUndercut();
  error UnsupportedDecimals();

  modifier onlyOperator() {
    if (msg.sender != operator) revert Unauthorized();
    _;
  }

  /// @dev Ops deposits only after A-tier wiring is frozen (pool/oracle/npm immutable).
  modifier whenWiringLocked() {
    if (!wiringLocked) revert WiringNotLocked();
    _;
  }

  constructor(address owner_) Ownable(owner_) {
    // Default 7-tier ladder: 1.3–1.5 … 3.0–3.3
    uint16[7] memory lo = [uint16(13_000), 15_000, 18_000, 21_000, 24_000, 27_000, 30_000];
    uint16[7] memory hi = [uint16(15_000), 18_000, 21_000, 24_000, 27_000, 30_000, 33_000];
    for (uint256 i = 0; i < 7; ++i) {
      lowerBps.push(lo[i]);
      upperBps.push(hi[i]);
    }
    params = LadderParams({
      tierCount: 7,
      maxDeviationBps: 1_000,
      waitBeforeForce: 48 hours,
      rehangMinBps: 11_000,
      rehangMaxBps: 35_000,
      rehangCooldown: 30 days,
      shortTwapSeconds: 30 minutes,
      maxShortDeviationBps: 300
    });
  }

  // -------------------------------------------------------------------------
  // Wiring (A-tier)
  // -------------------------------------------------------------------------

  /// @notice Set/rotate ops multisig. Allowed after `lockWiring` (timelock can rotate keys without reopening pool wiring).
  function setOperator(address operator_) external onlyOwner {
    if (operator_ == address(0)) revert ZeroAddress();
    emit OperatorUpdated(operator, operator_);
    operator = operator_;
  }

  function setWiring(
    address bee_,
    address wbnb_,
    address pool_,
    address npm_,
    address oracle_
  ) external onlyOwner whenWiringUnlocked {
    if (
      bee_ == address(0) || wbnb_ == address(0) || pool_ == address(0) || npm_ == address(0)
        || oracle_ == address(0)
    ) {
      revert ZeroAddress();
    }
    IPancakeV3Pool p = IPancakeV3Pool(pool_);
    address t0 = p.token0();
    address t1 = p.token1();
    if (!((t0 == bee_ && t1 == wbnb_) || (t0 == wbnb_ && t1 == bee_))) revert InvalidParams();

    // Same data source as protocol TWAP: oracle must read this exact pool.
    if (IHoneyPriceOracle(oracle_).beeWbnbV3Pool() != pool_) revert OraclePoolMismatch();

    uint8 beeDec = IERC20Metadata(bee_).decimals();
    uint8 wbnbDec = IERC20Metadata(wbnb_).decimals();
    if (beeDec != 18 || wbnbDec != 18) revert UnsupportedDecimals();

    bee = IERC20(bee_);
    wbnb = IERC20(wbnb_);
    pool = p;
    npm = IPancakeV3NonfungiblePositionManager(npm_);
    oracle = IHoneyPriceOracle(oracle_);
    poolFee = p.fee();
    beeIsToken0 = t0 == bee_;
    beeDecimals = beeDec;
    wbnbDecimals = wbnbDec;
    emit WiringAddressesUpdated();
  }

  function lockWiring() external onlyOwner {
    if (operator == address(0) || address(bee) == address(0)) revert InvalidParams();
    _lockWiring();
  }

  // -------------------------------------------------------------------------
  // Params (timelock / owner)
  // -------------------------------------------------------------------------

  function setLadderParams(
    uint8 tierCount,
    uint16[] calldata lowerBps_,
    uint16[] calldata upperBps_,
    uint16 maxDeviationBps,
    uint32 waitBeforeForce,
    uint16 rehangMinBps,
    uint16 rehangMaxBps,
    uint32 rehangCooldown,
    uint32 shortTwapSeconds,
    uint16 maxShortDeviationBps
  ) external onlyOwner {
    if (tierCount < MIN_TIERS || tierCount > MAX_TIERS) revert InvalidParams();
    if (lowerBps_.length != tierCount || upperBps_.length != tierCount) revert InvalidParams();
    if (maxDeviationBps == 0 || maxDeviationBps > MAX_DEVIATION_BPS) revert InvalidParams();
    if (waitBeforeForce == 0 || waitBeforeForce > MAX_WAIT) revert InvalidParams();
    if (rehangMinBps < 11_000 || rehangMaxBps > 35_000 || rehangMinBps >= rehangMaxBps) {
      revert InvalidParams();
    }
    if (rehangCooldown == 0) revert InvalidParams();
    if (lowerBps_[0] < 11_000) revert InvalidParams();
    if (shortTwapSeconds == 0) revert InvalidParams();
    if (maxShortDeviationBps == 0 || maxShortDeviationBps > MAX_SHORT_DEVIATION_BPS) {
      revert InvalidParams();
    }

    for (uint256 i = 0; i < tierCount; ++i) {
      if (lowerBps_[i] >= upperBps_[i]) revert InvalidParams();
      if (i > 0 && lowerBps_[i] != upperBps_[i - 1]) revert InvalidParams();
      if (i > 0 && lowerBps_[i] <= lowerBps_[i - 1]) revert InvalidParams();
    }

    delete lowerBps;
    delete upperBps;
    for (uint256 i = 0; i < tierCount; ++i) {
      lowerBps.push(lowerBps_[i]);
      upperBps.push(upperBps_[i]);
    }
    params = LadderParams({
      tierCount: tierCount,
      maxDeviationBps: maxDeviationBps,
      waitBeforeForce: waitBeforeForce,
      rehangMinBps: rehangMinBps,
      rehangMaxBps: rehangMaxBps,
      rehangCooldown: rehangCooldown,
      shortTwapSeconds: shortTwapSeconds,
      maxShortDeviationBps: maxShortDeviationBps
    });
    emit ParamsUpdated(
      tierCount,
      maxDeviationBps,
      waitBeforeForce,
      rehangMinBps,
      rehangMaxBps,
      rehangCooldown,
      shortTwapSeconds,
      maxShortDeviationBps
    );
    emit BandMultiplesUpdated(lowerBps_, upperBps_);
  }

  // -------------------------------------------------------------------------
  // Deposit / place (operator)
  // -------------------------------------------------------------------------

  /// @notice Pull BEE into the ladder. Resets the force-place clock to now.
  /// @dev Force-place wait is configurable (default 48 hours, hard cap 7 days via `MAX_WAIT`).
  function deposit(uint256 beeAmount) external nonReentrant onlyOperator whenWiringLocked {
    if (beeAmount == 0) revert ZeroAmount();
    bee.safeTransferFrom(msg.sender, address(this), beeAmount);
    lastDepositAt = uint64(block.timestamp);
    pendingBee += beeAmount;
    emit Deposited(msg.sender, beeAmount, pendingBee, lastDepositAt);
  }

  /// @notice Place `beeAmount` of pending BEE into the current ladder bands.
  function place(uint256 beeAmount, int24 minTick, int24 maxTick, uint256 deadline)
    external
    nonReentrant
    onlyOperator
    whenWiringLocked
    returns (uint256 batchId)
  {
    batchId = _place(beeAmount, minTick, maxTick, deadline);
  }

  /// @notice Deposit then place in one transaction (reverts entirely if place is blocked by deviation).
  function depositAndPlace(uint256 beeAmount, int24 minTick, int24 maxTick, uint256 deadline)
    external
    nonReentrant
    onlyOperator
    whenWiringLocked
    returns (uint256 batchId)
  {
    if (beeAmount == 0) revert ZeroAmount();
    bee.safeTransferFrom(msg.sender, address(this), beeAmount);
    lastDepositAt = uint64(block.timestamp);
    pendingBee += beeAmount;
    emit Deposited(msg.sender, beeAmount, pendingBee, lastDepositAt);
    batchId = _place(beeAmount, minTick, maxTick, deadline);
  }

  function _place(uint256 beeAmount, int24 minTick, int24 maxTick, uint256 deadline)
    internal
    returns (uint256 batchId)
  {
    if (beeAmount == 0) revert ZeroAmount();
    if (beeAmount > pendingBee) revert InsufficientPending();

    _requireExecutionBounds(minTick, maxTick, deadline);
    (uint256 twap, uint256 shortTwap, uint256 spot, int24 currentTick, bool forcePlace) =
      _pricesOrRevert(/* allowForceLong */ true);

    uint8 tiers = params.tierCount;
    uint256 perTier = beeAmount / tiers;
    if (perTier == 0) revert AmountTooSmallForTiers();
    // Equal-split remainder stays pending (still locked in contract) for a later place.
    uint256 placeAmount = perTier * tiers;
    uint256 remainder = beeAmount - placeAmount;

    pendingBee -= beeAmount;
    pendingBee += remainder;
    // lastDepositAt is NOT cleared when remainder remains — force-place is keyed off last deposit only.

    int24[] memory tickLower = new int24[](tiers);
    int24[] memory tickUpper = new int24[](tiers);
    _buildBands(twap, currentTick, pool.tickSpacing(), tickLower, tickUpper);

    batchId = nextBatchId++;
    uint256[] memory tokenIds = new uint256[](tiers);
    uint256 mintedBee = _mintTierBatch(batchId, perTier, tickLower, tickUpper, tokenIds);

    batches[batchId] = Batch({
      placedAt: uint64(block.timestamp),
      beeTotal: mintedBee,
      twap1e18: twap,
      tierCount: tiers
    });
    emit BatchPlaced(batchId, mintedBee, twap, shortTwap, spot, forcePlace, tokenIds);
  }

  /// @dev 24h TWAP vs spot may force-place after wait; short-window TWAP never exempt.
  function _pricesOrRevert(bool allowForceLong)
    internal
    view
    returns (
      uint256 twap,
      uint256 shortTwap,
      uint256 spot,
      int24 currentTick,
      bool forcePlace
    )
  {
    twap = oracle.getBeeWbnbTwap1e18();
    uint160 sqrtPriceX96;
    (sqrtPriceX96, currentTick,,,,,) = pool.slot0();
    spot = _beeWbnbFromSqrtX96(sqrtPriceX96);
    shortTwap = _shortTwap1e18();

    if (_deviationBps(spot, shortTwap) > params.maxShortDeviationBps) revert ShortDeviationTooHigh();

    if (_deviationBps(spot, twap) > params.maxDeviationBps) {
      if (
        !allowForceLong || lastDepositAt == 0
          || block.timestamp < uint256(lastDepositAt) + params.waitBeforeForce
      ) {
        revert DeviationTooHigh();
      }
      forcePlace = true;
    }
  }

  function _shortTwap1e18() internal view returns (uint256) {
    uint32 secondsAgo = params.shortTwapSeconds;
    uint32[] memory secondsAgos = new uint32[](2);
    secondsAgos[0] = secondsAgo;
    secondsAgos[1] = 0;
    (int56[] memory tickCumulatives,) = pool.observe(secondsAgos);
    int56 tickCumulativesDelta = tickCumulatives[1] - tickCumulatives[0];
    int56 period = int56(uint56(secondsAgo));
    int24 avgTick = int24(tickCumulativesDelta / period);
    // Round toward negative infinity (Uniswap OracleLibrary convention).
    if (tickCumulativesDelta < 0 && (tickCumulativesDelta % period != 0)) avgTick--;
    return _beeWbnbFromSqrtX96(TickMath.getSqrtRatioAtTick(avgTick));
  }

  function _requireExecutionBounds(int24 minTick, int24 maxTick, uint256 deadline) internal view {
    if (block.timestamp > deadline) revert DeadlineExpired();
    if (minTick > maxTick) revert InvalidParams();
    (, int24 currentTick,,,,,) = pool.slot0();
    if (currentTick < minTick || currentTick > maxTick) revert TickOutOfBounds();
  }

  function _mintTierBatch(
    uint256 batchId,
    uint256 perTier,
    int24[] memory tickLower,
    int24[] memory tickUpper,
    uint256[] memory tokenIds
  ) internal returns (uint256 mintedBee) {
    uint256 tiers = tickLower.length;
    uint256 approveAmt = perTier * tiers;
    bee.forceApprove(address(npm), approveAmt);
    for (uint256 i = 0; i < tiers; ++i) {
      (uint256 tokenId, uint256 usedBee) = _mintBeePosition(tickLower[i], tickUpper[i], perTier);
      mintedBee += usedBee;
      tokenIds[i] = tokenId;
      _recordNewPosition(batchId, tokenId, tickLower[i], tickUpper[i], usedBee);
    }
    bee.forceApprove(address(npm), 0);
  }

  function _recordNewPosition(
    uint256 batchId,
    uint256 tokenId,
    int24 tickLower,
    int24 tickUpper,
    uint256 usedBee
  ) internal {
    positionsByTokenId[tokenId] = PositionMeta({
      batchId: batchId,
      tokenId: tokenId,
      tickLower: tickLower,
      tickUpper: tickUpper,
      beePlaced: usedBee,
      lastRehangAt: 0,
      permanentlyFrozen: false
    });
    _pushAllTokenId(tokenId);
    batchTokenIds[batchId].push(tokenId);
  }

  // -------------------------------------------------------------------------
  // Rehang (owner / timelock)
  // -------------------------------------------------------------------------

  /// @notice Remint an unfilled BEE-only position into a new band. Returns false if newly frozen.
  function rehangUnfilled(
    uint256 tokenId,
    int24 newTickLower,
    int24 newTickUpper,
    int24 minTick,
    int24 maxTick,
    uint256 deadline
  ) external nonReentrant onlyOwner returns (bool) {
    _requireExecutionBounds(minTick, maxTick, deadline);
    // Reject already-frozen before price checks so ops can read a clear freeze error.
    PositionMeta storage existing = positionsByTokenId[tokenId];
    if (existing.tokenId == 0) revert UnknownPosition();
    if (existing.permanentlyFrozen) revert PositionFrozenErr();

    (, uint256 shortTwap,,,) = _pricesOrRevert(/* allowForceLong */ false);

    if (!_tryRequireRehangable(tokenId)) {
      emit RehangSkipped(tokenId);
      return false;
    }

    // DBL-20: collect fees first (liquidity untouched). Counterparty fee is proof of a fill.
    (uint256 fee0, uint256 fee1) = _collectPositionFees(tokenId);
    if (_counterpartyFee(fee0, fee1) > DUST) {
      existing.permanentlyFrozen = true;
      emit PositionFrozen(tokenId);
      emit RehangSkipped(tokenId);
      return false;
    }

    _validateRehangTicks(newTickLower, newTickUpper);

    uint256 beeBefore = bee.balanceOf(address(this));
    uint256 wbnbBefore = wbnb.balanceOf(address(this));
    _pullPositionToSelf(tokenId);
    _burnEmptyPosition(tokenId);

    uint256 mintBee = bee.balanceOf(address(this)) - beeBefore;
    if (mintBee == 0) revert ZeroAmount();

    (uint256 newTokenId, uint256 usedBee) = _mintBeePosition(newTickLower, newTickUpper, mintBee);
    if (bee.balanceOf(address(this)) + DUST < beeBefore) revert BalanceDecreased();
    if (wbnb.balanceOf(address(this)) + DUST < wbnbBefore) revert BalanceDecreased();
    // DBL-21: require usedBee >= needBee - DUST, where needBee is the V3-budgeted BEE consumption.
    uint256 needBee = _needBeeForMint(newTickLower, newTickUpper, mintBee);
    if (usedBee + DUST < needBee) revert InsufficientRemintConsumption();
    _replacePositionMeta(tokenId, newTokenId, newTickLower, newTickUpper, usedBee);
    emit PositionRehung(tokenId, newTokenId, newTickLower, newTickUpper, shortTwap);
    return true;
  }

  /// @dev After decrease+collect, burn the empty NPM NFT so fees cannot accrue on an orphan id.
  function _burnEmptyPosition(uint256 tokenId) internal {
    (,,,,,,, uint128 liquidity,,, uint128 owed0, uint128 owed1) = npm.positions(tokenId);
    if (liquidity != 0 || owed0 != 0 || owed1 != 0) revert InvalidParams();
    npm.burn(tokenId);
    emit PositionBurned(tokenId);
  }

  /// @dev Returns false when the position was just frozen (caller should skip, not revert).
  ///      Caller has already rejected unknown and already-frozen positions.
  function _tryRequireRehangable(uint256 tokenId) internal returns (bool) {
    PositionMeta storage pos = positionsByTokenId[tokenId];
    if (!_isCurrentlyBeeOnly(tokenId)) {
      pos.permanentlyFrozen = true;
      emit PositionFrozen(tokenId);
      return false;
    }
    if (pos.lastRehangAt != 0 && block.timestamp < uint256(pos.lastRehangAt) + params.rehangCooldown)
    {
      revert RehangCooldownActive();
    }
    return true;
  }

  function _validateRehangTicks(int24 newTickLower, int24 newTickUpper) internal view {
    int24 spacing = pool.tickSpacing();
    if (newTickLower >= newTickUpper) revert InvalidParams();
    if (newTickLower % spacing != 0 || newTickUpper % spacing != 0) revert InvalidParams();
    if (!_widthMatchesParams(newTickUpper - newTickLower, spacing)) revert InvalidParams();

    uint256 twapNow = oracle.getBeeWbnbTwap1e18();
    uint256 lowerPrice = _beeWbnbFromTicks(newTickLower, newTickUpper);
    if (
      lowerPrice < FullMath.mulDiv(twapNow, params.rehangMinBps, BPS_DENOM)
        || lowerPrice > FullMath.mulDiv(twapNow, params.rehangMaxBps, BPS_DENOM)
    ) {
      revert RehangOutOfBounds();
    }

    (, int24 spotTick,,,,,) = pool.slot0();
    if (beeIsToken0) {
      if (newTickLower <= spotTick) revert InvalidParams();
    } else if (newTickUpper > spotTick) {
      revert InvalidParams();
    }
  }

  function _widthMatchesParams(int24 newWidth, int24 spacing) internal view returns (bool) {
    uint256 twap = oracle.getBeeWbnbTwap1e18();
    (, int24 currentTick,,,,,) = pool.slot0();
    uint8 tiers = params.tierCount;
    int24[] memory lo = new int24[](tiers);
    int24[] memory hi = new int24[](tiers);
    _buildBands(twap, currentTick, spacing, lo, hi);
    for (uint256 i = 0; i < tiers; ++i) {
      if (hi[i] - lo[i] == newWidth) return true;
    }
    return false;
  }

  function _positionLiquidity(uint256 tokenId) internal view returns (uint128 liquidity) {
    (,,,,,,, liquidity,,,,) = npm.positions(tokenId);
  }

  function _collectPositionFees(uint256 tokenId)
    internal
    returns (uint256 amount0, uint256 amount1)
  {
    return npm.collect(
      IPancakeV3NonfungiblePositionManager.CollectParams({
        tokenId: tokenId,
        recipient: address(this),
        amount0Max: type(uint128).max,
        amount1Max: type(uint128).max
      })
    );
  }

  function _counterpartyFee(uint256 amount0, uint256 amount1) internal view returns (uint256) {
    return beeIsToken0 ? amount1 : amount0;
  }

  /// @dev BEE amount V3 would consume for a single-sided mint at the current spot (DBL-21).
  function _needBeeForMint(int24 tickLower, int24 tickUpper, uint256 mintBee)
    internal
    view
    returns (uint256 needBee)
  {
    (uint256 amount0, uint256 amount1) = _beeAmounts(mintBee);
    (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
    uint160 sqrtLower = TickMath.getSqrtRatioAtTick(tickLower);
    uint160 sqrtUpper = TickMath.getSqrtRatioAtTick(tickUpper);
    uint128 liq =
      LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtLower, sqrtUpper, amount0, amount1);
    (uint256 need0, uint256 need1) =
      LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, liq);
    needBee = beeIsToken0 ? need0 : need1;
  }

  function _pullPositionToSelf(uint256 tokenId) internal {
    uint128 liquidity = _positionLiquidity(tokenId);
    if (liquidity > 0) {
      npm.decreaseLiquidity(
        IPancakeV3NonfungiblePositionManager.DecreaseLiquidityParams({
          tokenId: tokenId,
          liquidity: liquidity,
          amount0Min: 0,
          amount1Min: 0,
          deadline: block.timestamp
        })
      );
    }
    _collectPositionFees(tokenId);
  }

  function _mintBeePosition(int24 tickLower, int24 tickUpper, uint256 mintBee)
    internal
    returns (uint256 newTokenId, uint256 usedBee)
  {
    (uint256 amount0, uint256 amount1) = _beeAmounts(mintBee);
    bee.forceApprove(address(npm), mintBee);
    uint256 used0;
    uint256 used1;
    _expectingNpmNft = true;
    (newTokenId,, used0, used1) = npm.mint(
      IPancakeV3NonfungiblePositionManager.MintParams({
        token0: beeIsToken0 ? address(bee) : address(wbnb),
        token1: beeIsToken0 ? address(wbnb) : address(bee),
        fee: poolFee,
        tickLower: tickLower,
        tickUpper: tickUpper,
        amount0Desired: amount0,
        amount1Desired: amount1,
        amount0Min: 0,
        amount1Min: 0,
        recipient: address(this),
        deadline: block.timestamp
      })
    );
    _expectingNpmNft = false;
    bee.forceApprove(address(npm), 0);
    usedBee = beeIsToken0 ? used0 : used1;
  }

  function _replacePositionMeta(
    uint256 oldTokenId,
    uint256 newTokenId,
    int24 newTickLower,
    int24 newTickUpper,
    uint256 usedBee
  ) internal {
    uint256 batchId = positionsByTokenId[oldTokenId].batchId;
    delete positionsByTokenId[oldTokenId];
    _removeFromAllTokenIds(oldTokenId);
    _removeTokenId(batchTokenIds[batchId], oldTokenId);

    positionsByTokenId[newTokenId] = PositionMeta({
      batchId: batchId,
      tokenId: newTokenId,
      tickLower: newTickLower,
      tickUpper: newTickUpper,
      beePlaced: usedBee,
      lastRehangAt: uint64(block.timestamp),
      permanentlyFrozen: false
    });
    _pushAllTokenId(newTokenId);
    batchTokenIds[batchId].push(newTokenId);
  }

  function _pushAllTokenId(uint256 tokenId) internal {
    allTokenIds.push(tokenId);
    _allTokenIdIndexPlusOne[tokenId] = allTokenIds.length; // 1-based
  }

  function _removeFromAllTokenIds(uint256 tokenId) internal {
    uint256 idxPlus = _allTokenIdIndexPlusOne[tokenId];
    if (idxPlus == 0) return;
    uint256 idx = idxPlus - 1;
    uint256 last = allTokenIds.length - 1;
    if (idx != last) {
      uint256 moved = allTokenIds[last];
      allTokenIds[idx] = moved;
      _allTokenIdIndexPlusOne[moved] = idx + 1;
    }
    allTokenIds.pop();
    delete _allTokenIdIndexPlusOne[tokenId];
  }

  function _removeTokenId(uint256[] storage arr, uint256 tokenId) internal {
    uint256 len = arr.length;
    for (uint256 i = 0; i < len; ++i) {
      if (arr[i] == tokenId) {
        arr[i] = arr[len - 1];
        arr.pop();
        return;
      }
    }
  }

  // -------------------------------------------------------------------------
  // Compound fees (operator) + freeze refresh (anyone)
  // -------------------------------------------------------------------------

  /// @notice Refresh permanent-freeze mark for a position. Write-only; does not move assets.
  function refreshFreeze(uint256 tokenId) external {
    if (positionsByTokenId[tokenId].tokenId == 0) revert UnknownPosition();
    _refreshFreeze(tokenId);
  }

  /// @notice Collect fees and compound idle balances into `tokenId`.
  /// @dev Counter-token fees above DUST permanently freeze the position (rehang only); compound continues.
  ///      Those fees are treated as execution evidence and may include third-party pool donations (DBL-24).
  function compoundFees(uint256 tokenId) external nonReentrant onlyOperator {
    PositionMeta storage pos = positionsByTokenId[tokenId];
    if (pos.tokenId == 0) revert UnknownPosition();
    _refreshFreeze(tokenId);
    _pricesOrRevert(/* allowForceLong */ false);

    (uint256 collected0, uint256 collected1) = _collectPositionFees(tokenId);

    // DBL-20: freshly collected counterparty fees prove the band traded; freeze blocks rehang only.
    if (!pos.permanentlyFrozen && _counterpartyFee(collected0, collected1) > DUST) {
      pos.permanentlyFrozen = true;
      emit PositionFrozen(tokenId);
    }

    // Idle BEE (exclude unplaced deposits) + all WBNB on contract — leftover-for-next-compound.
    uint256 beeBal = bee.balanceOf(address(this));
    uint256 wbnbBal = wbnb.balanceOf(address(this));
    uint256 idleBee = beeBal > pendingBee ? beeBal - pendingBee : 0;

    uint256 avail0 = beeIsToken0 ? idleBee : wbnbBal;
    uint256 avail1 = beeIsToken0 ? wbnbBal : idleBee;

    // Out-of-range positions only accept one side; zero the unusable side.
    (uint160 sqrtPriceX96, int24 tick,,,,,) = pool.slot0();
    if (tick < pos.tickLower) {
      avail1 = 0;
    } else if (tick >= pos.tickUpper) {
      avail0 = 0;
    }

    uint256 used0;
    uint256 used1;
    if (avail0 > 0 || avail1 > 0) {
      uint160 sqrtLower = TickMath.getSqrtRatioAtTick(pos.tickLower);
      uint160 sqrtUpper = TickMath.getSqrtRatioAtTick(pos.tickUpper);
      uint128 liq =
        LiquidityAmounts.getLiquidityForAmounts(sqrtPriceX96, sqrtLower, sqrtUpper, avail0, avail1);
      if (liq > 0) {
        // DBL-18: mins from amounts implied by budgeted liquidity.
        (uint256 expected0, uint256 expected1) =
          LiquidityAmounts.getAmountsForLiquidity(sqrtPriceX96, sqrtLower, sqrtUpper, liq);
        // DBL-25: NPM uses the stock library — pass need+1 (capped by avail), not full balances.
        uint256 amount0Desired = _tightenDesired(expected0, avail0);
        uint256 amount1Desired = _tightenDesired(expected1, avail1);
        if (beeIsToken0) {
          if (amount0Desired > 0) bee.forceApprove(address(npm), amount0Desired);
          if (amount1Desired > 0) wbnb.forceApprove(address(npm), amount1Desired);
        } else {
          if (amount0Desired > 0) wbnb.forceApprove(address(npm), amount0Desired);
          if (amount1Desired > 0) bee.forceApprove(address(npm), amount1Desired);
        }
        uint256 amount0Min =
          expected0 == 0 ? 0 : FullMath.mulDiv(expected0, COMPOUND_MIN_BPS, BPS_DENOM);
        uint256 amount1Min =
          expected1 == 0 ? 0 : FullMath.mulDiv(expected1, COMPOUND_MIN_BPS, BPS_DENOM);
        (, used0, used1) = npm.increaseLiquidity(
          IPancakeV3NonfungiblePositionManager.IncreaseLiquidityParams({
            tokenId: tokenId,
            amount0Desired: amount0Desired,
            amount1Desired: amount1Desired,
            amount0Min: amount0Min,
            amount1Min: amount1Min,
            deadline: block.timestamp
          })
        );
        bee.forceApprove(address(npm), 0);
        wbnb.forceApprove(address(npm), 0);
      }
    }

    emit FeesCompounded(tokenId, collected0, collected1, used0, used1);
  }

  /// @dev Pass expected+1 wei (capped by avail) to NPM so its stock LiquidityAmounts cannot overflow
  ///      (DBL-25). Do not special-case expected==0: near a boundary the unconstrained side rounds to 0
  ///      and must still send 1 wei so the stock in-range min is non-zero. Out-of-range sides keep
  ///      avail==0 so the cap still yields 0.
  function _tightenDesired(uint256 expected, uint256 avail) internal pure returns (uint256) {
    uint256 capped = expected + 1;
    return capped < avail ? capped : avail;
  }

  // -------------------------------------------------------------------------
  // Views
  // -------------------------------------------------------------------------

  /// @notice Page with `allTokenIds(i)` for `i < positionCount()`. Per-batch ids: `batchTokenIds(batchId, i)`
  ///         for `i < batches(batchId).tierCount`. Band multiples: `lowerBps(i)` / `upperBps(i)`.
  function positionCount() external view returns (uint256) {
    return allTokenIds.length;
  }

  // -------------------------------------------------------------------------
  // ERC721 / native BNB
  // -------------------------------------------------------------------------

  /// @notice Accepts only NPM mint/rehang callbacks while `_expectingNpmNft` is set.
  /// @dev Do not safeTransfer NFTs to this contract; unsolicited NFTs have no recovery path.
  function onERC721Received(address, address, uint256, bytes calldata)
    external
    view
    override
    returns (bytes4)
  {
    if (msg.sender != address(npm) || !_expectingNpmNft) revert UnexpectedNft();
    return IERC721Receiver.onERC721Received.selector;
  }

  receive() external payable {
    revert NativeBnbRejected();
  }

  fallback() external payable {
    revert NativeBnbRejected();
  }

  // -------------------------------------------------------------------------
  // Internals
  // -------------------------------------------------------------------------

  function _buildBands(
    uint256 twap,
    int24 currentTick,
    int24 spacing,
    int24[] memory tickLower,
    int24[] memory tickUpper
  ) internal view {
    uint8 tiers = params.tierCount;
    int24 highestUpper = currentTick;
    int24 lowestLower = currentTick;

    for (uint256 i = 0; i < tiers; ++i) {
      uint256 pLo = FullMath.mulDiv(twap, lowerBps[i], BPS_DENOM);
      uint256 pHi = FullMath.mulDiv(twap, upperBps[i], BPS_DENOM);
      (int24 lo, int24 hi) = _ticksForBeeWbnbBand(pLo, pHi, spacing);

      if (beeIsToken0) {
        // Need lo > currentTick for pure BEE. Shift up if at/below spot OR if the band would
        // sit below the already-placed chain (spot smash can push early tiers past later naturals).
        if (hi <= currentTick || lo <= currentTick || (i > 0 && lo < highestUpper)) {
          int24 width = hi - lo;
          lo = _ceilToSpacing(highestUpper > currentTick ? highestUpper : currentTick + 1, spacing);
          if (lo <= currentTick) lo = _ceilToSpacing(currentTick + 1, spacing);
          hi = lo + width;
          hi = _floorToSpacing(hi, spacing);
          if (hi <= lo) hi = lo + spacing;
        }
        if (hi > highestUpper) highestUpper = hi;
      } else {
        // beeIsToken1: pure BEE when currentTick >= hi. Higher beeWbnb → lower uni ticks.
        // Also re-attach if the band would sit above the already-placed downward chain.
        if (lo >= currentTick || hi > currentTick || (i > 0 && hi > lowestLower)) {
          int24 width = hi - lo;
          int24 attachAt = lowestLower < currentTick ? lowestLower : currentTick;
          hi = _floorToSpacing(attachAt - 1, spacing);
          if (hi > currentTick) hi = _floorToSpacing(currentTick, spacing);
          lo = _floorToSpacing(hi - width, spacing);
          if (lo >= hi) lo = hi - spacing;
        }
        if (lo < lowestLower) lowestLower = lo;
      }

      tickLower[i] = lo;
      tickUpper[i] = hi;
    }

    _enforceBandContiguity(tickLower, tickUpper, twap);
  }

  /// @dev Keep tiers first-to-last contiguous after snap/shift without undercutting sell floors (DBL-12).
  ///      Raise/move the previous tier edge to meet the later tier; never pull the later sell edge back.
  function _enforceBandContiguity(
    int24[] memory tickLower,
    int24[] memory tickUpper,
    uint256 twap
  ) internal view {
    uint256 tiers = tickLower.length;
    if (beeIsToken0) {
      // Upward: tickLower[i] == tickUpper[i-1]. Raise previous upper to later lower.
      for (uint256 i = 1; i < tiers; ++i) {
        if (tickLower[i] == tickUpper[i - 1]) continue;
        tickUpper[i - 1] = tickLower[i];
        if (tickUpper[i - 1] <= tickLower[i - 1]) revert InvalidParams();
      }
    } else {
      // Downward: tickUpper[i] == tickLower[i-1]. Move previous lower to later upper.
      for (uint256 i = 1; i < tiers; ++i) {
        if (tickUpper[i] == tickLower[i - 1]) continue;
        tickLower[i - 1] = tickUpper[i];
        if (tickLower[i - 1] >= tickUpper[i - 1]) revert InvalidParams();
      }
    }

    // Re-check every tier sell edge still meets configured TWAP multiple.
    for (uint256 i = 0; i < tiers; ++i) {
      uint256 floor = FullMath.mulDiv(twap, lowerBps[i], BPS_DENOM);
      int24 sellTick = beeIsToken0 ? tickLower[i] : tickUpper[i];
      uint256 sellEdge = _beeWbnbFromSqrtX96(TickMath.getSqrtRatioAtTick(sellTick));
      if (sellEdge < floor) revert BandFloorUndercut();
    }
  }

  function _ticksForBeeWbnbBand(uint256 pLo, uint256 pHi, int24 spacing)
    internal
    view
    returns (int24 tickLower, int24 tickUpper)
  {
    if (beeIsToken0) {
      // HPA-10: ceil lower edge so the configured minimum sell price is not undercut.
      tickLower = _ceilToSpacing(_tickFromBeeWbnb(pLo), spacing);
      tickUpper = _floorToSpacing(_tickFromBeeWbnb(pHi), spacing);
      if (tickUpper <= tickLower) tickUpper = tickLower + spacing;
      // After rounding, lower price must still be >= configured pLo.
      uint256 roundedLo = _beeWbnbFromSqrtX96(TickMath.getSqrtRatioAtTick(tickLower));
      if (roundedLo < pLo) {
        tickLower = tickLower + spacing;
        if (tickUpper <= tickLower) tickUpper = tickLower + spacing;
      }
    } else {
      // Higher beeWbnb → lower uni tick. Band [pLo,pHi] → [tick(pHi), tick(pLo)].
      // For beeIsToken1 the sell-side edge is tickUpper (maps to pLo); floor keeps it <= pLo side —
      // ceil the sell edge in tick space means flooring tickUpper so price is not below pLo.
      tickLower = _floorToSpacing(_tickFromBeeWbnb(pHi), spacing);
      tickUpper = _floorToSpacing(_tickFromBeeWbnb(pLo), spacing);
      if (tickUpper <= tickLower) tickUpper = tickLower + spacing;
      // Ensure upper-edge price (beeWbnb) is still >= pLo after flooring.
      uint256 roundedLo = _beeWbnbFromSqrtX96(TickMath.getSqrtRatioAtTick(tickUpper));
      if (roundedLo < pLo) {
        // Lower uni tick → higher beeWbnb; move upper tick down one spacing.
        tickUpper = tickUpper - spacing;
        if (tickUpper <= tickLower) tickLower = tickUpper - spacing;
      }
    }
  }

  function _tickFromBeeWbnb(uint256 beeWbnb1e18) internal view returns (int24) {
    uint160 sqrtP = _sqrtX96FromBeeWbnb(beeWbnb1e18);
    return TickMath.getTickAtSqrtRatio(sqrtP);
  }

  function _sqrtX96FromBeeWbnb(uint256 beeWbnbWhole1e18) internal view returns (uint160) {
    if (beeWbnbWhole1e18 == 0) revert InvalidParams();
    // Convert whole-token 1e18 TWAP to native wei ratio (same inverse as BeeHoneyPriceOracle).
    uint256 native1e18 = _wholeToNativeBeeWbnb(beeWbnbWhole1e18);
    if (beeIsToken0) {
      return _encodeSqrtRatioX96(native1e18, PRICE_SCALE);
    }
    return _encodeSqrtRatioX96(PRICE_SCALE, native1e18);
  }

  function _beeWbnbFromSqrtX96(uint160 sqrtPriceX96) internal view returns (uint256) {
    uint256 priceToken0InToken1 = FullMath.mulDiv(
      FullMath.mulDiv(uint256(sqrtPriceX96), uint256(sqrtPriceX96), 1 << 96), PRICE_SCALE, 1 << 96
    );
    uint256 beeInWbnbNative;
    if (beeIsToken0) {
      if (priceToken0InToken1 == 0) revert InvalidParams();
      beeInWbnbNative = priceToken0InToken1;
    } else {
      if (priceToken0InToken1 == 0) revert InvalidParams();
      beeInWbnbNative = FullMath.mulDiv(PRICE_SCALE, PRICE_SCALE, priceToken0InToken1);
    }
    return _nativeToWholeBeeWbnb(beeInWbnbNative);
  }

  /// @dev Match BeeHoneyPriceOracle decimal normalization (whole WBNB per whole BEE @ 1e18).
  function _nativeToWholeBeeWbnb(uint256 native1e18) internal view returns (uint256) {
    if (beeDecimals >= wbnbDecimals) {
      return native1e18 * (10 ** uint256(beeDecimals - wbnbDecimals));
    }
    return native1e18 / (10 ** uint256(wbnbDecimals - beeDecimals));
  }

  function _wholeToNativeBeeWbnb(uint256 whole1e18) internal view returns (uint256) {
    if (beeDecimals >= wbnbDecimals) {
      return whole1e18 / (10 ** uint256(beeDecimals - wbnbDecimals));
    }
    return whole1e18 * (10 ** uint256(wbnbDecimals - beeDecimals));
  }

  /// @dev Lower-edge beeWbnb for a tick range (for rehang bounds). HPA-15: no useLower branch.
  function _beeWbnbFromTicks(int24 tickLower, int24 tickUpper) internal view returns (uint256) {
    int24 tick = beeIsToken0 ? tickLower : tickUpper;
    return _beeWbnbFromSqrtX96(TickMath.getSqrtRatioAtTick(tick));
  }

  function _encodeSqrtRatioX96(uint256 amount1, uint256 amount0)
    internal
    pure
    returns (uint160)
  {
    if (amount0 == 0) revert InvalidParams();
    uint256 ratioX192 = FullMath.mulDiv(amount1, 1 << 192, amount0);
    return uint160(_sqrt(ratioX192));
  }

  function _sqrt(uint256 x) internal pure returns (uint256 y) {
    if (x == 0) return 0;
    uint256 z = (x + 1) / 2;
    y = x;
    while (z < y) {
      y = z;
      z = (x / z + z) / 2;
    }
  }

  function _floorToSpacing(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 compressed = tick / spacing;
    if (tick < 0 && tick % spacing != 0) compressed--;
    return compressed * spacing;
  }

  function _ceilToSpacing(int24 tick, int24 spacing) internal pure returns (int24) {
    int24 floored = _floorToSpacing(tick, spacing);
    if (floored == tick) return floored;
    return floored + spacing;
  }

  function _beeAmounts(uint256 beeAmount)
    internal
    view
    returns (uint256 amount0, uint256 amount1)
  {
    if (beeIsToken0) {
      amount0 = beeAmount;
      amount1 = 0;
    } else {
      amount0 = 0;
      amount1 = beeAmount;
    }
  }

  function _deviationBps(uint256 spot, uint256 twap) internal pure returns (uint256) {
    if (twap == 0) return type(uint256).max;
    uint256 diff = spot > twap ? spot - twap : twap - spot;
    return FullMath.mulDiv(diff, BPS_DENOM, twap);
  }

  function _refreshFreeze(uint256 tokenId) internal {
    PositionMeta storage pos = positionsByTokenId[tokenId];
    if (pos.permanentlyFrozen) return;
    if (!_isCurrentlyBeeOnly(tokenId)) {
      pos.permanentlyFrozen = true;
      emit PositionFrozen(tokenId);
    }
  }

  /// @dev Pure BEE iff counterparty principal and counterparty tokensOwed are both <= DUST (DBL-23).
  ///      Uses getAmountsForLiquidity at the current spot so a one-tick entry with zero rounded
  ///      counterparty principal does not freeze. tokensOwed still only updates on collect/decrease —
  ///      a range entered then left without a poke may still look BEE-only (accepted; see audit note).
  function _isCurrentlyBeeOnly(uint256 tokenId) internal view returns (bool) {
    (
      ,
      ,
      ,
      ,
      ,
      int24 tickLower,
      int24 tickUpper,
      uint128 liquidity,
      ,
      ,
      uint128 tokensOwed0,
      uint128 tokensOwed1
    ) = npm.positions(tokenId);

    if (_counterpartyFee(tokensOwed0, tokensOwed1) > DUST) return false;
    if (liquidity == 0) return true;

    (uint160 sqrtPriceX96,,,,,,) = pool.slot0();
    (uint256 amount0, uint256 amount1) = LiquidityAmounts.getAmountsForLiquidity(
      sqrtPriceX96,
      TickMath.getSqrtRatioAtTick(tickLower),
      TickMath.getSqrtRatioAtTick(tickUpper),
      liquidity
    );
    return _counterpartyFee(amount0, amount1) <= DUST;
  }
}
