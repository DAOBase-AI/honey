// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyConfig} from "./HoneyConfig.sol";
import {HoneyReferral} from "./HoneyReferral.sol";
import {HoneyPositionRegistry} from "./HoneyPositionRegistry.sol";
import {IHoneyPositionRegistry} from "./interfaces/IHoneyPositionRegistry.sol";
import {IHoneyBuyingGate} from "./interfaces/IHoneyBuyingGate.sol";
import {HoneyInsuranceVault} from "./HoneyInsuranceVault.sol";
import {HoneyBeeBank} from "./HoneyBeeBank.sol";
import {HoneyStakingPool} from "./HoneyStakingPool.sol";
import {HoneyRoyalJellyPool} from "./HoneyRoyalJellyPool.sol";
import {IHoneyPriceOracle} from "./interfaces/IHoneyPriceOracle.sol";
import {IPancakeRouter02, IPancakeFactory} from "./interfaces/IPancakeRouter02.sol";
import {IPancakePair} from "./interfaces/IPancakePair.sol";
import {IPancakeV3SwapRouter} from "./interfaces/IPancakeV3SwapRouter.sol";
import {IWBNB} from "./interfaces/IWBNB.sol";
import {HoneyOperableWithEmergency} from "./HoneyOperableWithEmergency.sol";

/// @title HoneyContribute
/// @notice CTR-004/005/011 — single BNB entry path for all deposits.
/// @dev Scheme B deposit price protection:
///      - BEE leg: no tight oracle revert floor; credit principal to BEE actually bought
///        (24h TWAP valuation, 1% grace, 10% abort). Callers do not supply mins.
///      - HONEY legs: pre-trade V2 reserve quote × 90% while buying is disabled;
///        switch to oracle floor (5%) when `HoneyToken.buyingEnabled()`.
///      - BeeBank pull size still uses oracle TWAP on paidUsd (HIP-03).
///      Atomic flow per deposit:
///        1. 30% BNB → Insurance Vault (first deposit) or surplusReceiver (follow-on)
///        2. 70% BNB → Pancake BEE buy
///        3. BEE split 60/5/5 → LP / staking / jelly
///        4. BEE Bank pull (oracle USD-equiv of paidUsd) → HONEY → Reserve
///        5. Position update with creditedUsd principal
contract HoneyContribute is HoneyOperableWithEmergency, Pausable {
  using SafeERC20 for IERC20;

  /// @dev BEE split: 60 + 5 + 5 parts of the purchased BEE total (70 denominator).
  uint256 private constant BEE_PARTS = 70;
  uint256 private constant BEE_LP_PART = 60;
  uint256 private constant BEE_STAKE_PART = 5;
  uint256 private constant BEE_JELLY_PART = 5;

  IERC20 public immutable beeToken;
  IERC20 public immutable honeyToken;

  HoneyConfig public config;
  HoneyReferral public referral;
  HoneyPositionRegistry public positionRegistry;
  HoneyInsuranceVault public insuranceVault;
  HoneyBeeBank public beeBank;
  HoneyStakingPool public stakingPool;
  HoneyRoyalJellyPool public jellyPool;
  IHoneyPriceOracle public priceOracle;

  IPancakeRouter02 public v2Router;
  IPancakeV3SwapRouter public v3Router;

  uint24 public v3PoolFee = 2500;
  bool public useV3Router;

  address public constant LP_BURN_ADDRESS = 0x000000000000000000000000000000000000dEaD;

  event PriceOracleUpdated(address indexed previousOracle, address indexed newOracle);
  event RoutersUpdated(address indexed v2Router, address indexed v3Router, bool useV3);
  event V3PoolFeeUpdated(uint24 previousFee, uint24 newFee);
  /// @param paidUsd Chainlink USD of msg.value.
  /// @param depositUsd Credited principal (Scheme B; ≤ paidUsd).
  event Contributed(
    address indexed user,
    uint256 bnbAmount,
    uint256 paidUsd,
    uint256 depositUsd,
    uint256 beeBought,
    uint256 positionId,
    bool isFirstDeposit
  );

  error BelowMinUsd();
  error LimitExceeded();
  error ReferrerNotBound();
  error PermanentlyBanned();
  error InsuranceRequestPending();
  error InsufficientBeeOut();
  error InsufficientHoneyOut();
  error IncompleteSwap();
  error OracleNotConfigured();
  error HoneyPairNotConfigured();

  /// @notice Constructor wiring for CTR-004 (wraps ≥5 args to avoid stack-too-deep).
  struct InitParams {
    address beeToken;
    address honeyToken;
    address config;
    address referral;
    address positionRegistry;
    address insuranceVault;
    address beeBank;
    address stakingPool;
    address jellyPool;
    address owner;
  }

  /// @notice Preview of Scheme B floors / credit for a prospective contribute.
  struct ContributePreview {
    uint256 paidUsd;
    uint256 buyBnb;
    uint256 expectedBee;
    uint256 minBeeOut;
    uint256 expectedBeePull;
    uint256 minLpHoneyOut;
    uint256 minBankHoneyOut;
  }

  constructor(InitParams memory p) HoneyOperableWithEmergency(p.owner) {
    if (
      p.beeToken == address(0) || p.honeyToken == address(0) || p.config == address(0)
        || p.referral == address(0) || p.positionRegistry == address(0)
        || p.insuranceVault == address(0) || p.beeBank == address(0) || p.stakingPool == address(0)
        || p.jellyPool == address(0)
    ) {
      revert ZeroAddress();
    }

    beeToken = IERC20(p.beeToken);
    honeyToken = IERC20(p.honeyToken);
    config = HoneyConfig(p.config);
    referral = HoneyReferral(p.referral);
    positionRegistry = HoneyPositionRegistry(p.positionRegistry);
    insuranceVault = HoneyInsuranceVault(payable(p.insuranceVault));
    beeBank = HoneyBeeBank(p.beeBank);
    stakingPool = HoneyStakingPool(p.stakingPool);
    jellyPool = HoneyRoyalJellyPool(p.jellyPool);
  }

  function setPriceOracle(address oracle_) external onlyOwner {
    if (oracle_ == address(0)) revert ZeroAddress();
    address previous = address(priceOracle);
    priceOracle = IHoneyPriceOracle(oracle_);
    emit PriceOracleUpdated(previous, oracle_);
  }

  function setRouters(address v2Router_, address v3Router_, bool useV3_) external onlyOwner {
    v2Router = IPancakeRouter02(v2Router_);
    v3Router = IPancakeV3SwapRouter(v3Router_);
    useV3Router = useV3_;
    emit RoutersUpdated(v2Router_, v3Router_, useV3_);
  }

  function setV3PoolFee(uint24 fee) external onlyOwner {
    uint24 previous = v3PoolFee;
    v3PoolFee = fee;
    emit V3PoolFeeUpdated(previous, fee);
  }

  /// @notice CTR-016 Pauser — halt deposits (owner or operator).
  function pauseContribute() external onlyOwnerOrOperator {
    _pause();
  }

  function unpauseContribute() external onlyOwnerOrOperator {
    _unpause();
  }

  /// @notice USD (1e18) for `bnbAmount` wei via the on-chain oracle (paid / Chainlink).
  function previewDepositUsd(uint256 bnbAmount) external view returns (uint256) {
    return _consultDepositUsd(bnbAmount);
  }

  /// @notice Scheme B preview: BEE abort floor + HONEY mins for a prospective contribute.
  /// @dev `minBankHoneyOut` is aligned with execution after the LP leg (HIP-45), using
  ///      effective pair balances (HIP-42). Skipped / dust bank pulls report 0 (HIP-44).
  function previewContribute(uint256 bnbAmount) external view returns (ContributePreview memory p) {
    p.paidUsd = _consultDepositUsd(bnbAmount);
    uint256 insuranceBnb = (bnbAmount * HoneyConstants.BNB_INSURANCE_BPS) / HoneyConstants.BPS;
    p.buyBnb = bnbAmount - insuranceBnb;
    uint256 buyUsd = _consultDepositUsd(p.buyBnb);
    uint256 refPrice = _beeUsdPrice();
    p.expectedBee = _usdToTokenAmount(buyUsd, refPrice);
    p.minBeeOut = (p.expectedBee * (HoneyConstants.BPS - HoneyConstants.CONTRIBUTE_BEE_ABORT_BPS))
      / HoneyConstants.BPS;

    uint256 lpBee = (p.expectedBee * BEE_LP_PART) / BEE_PARTS;
    (uint256 reserveBee, uint256 reserveHoney) = _effectivePairReserves();
    uint256 swapBee = _optimalBeeToSwapWithReserve(lpBee, reserveBee);
    p.minLpHoneyOut = _minHoneyOutForBeeWithReserves(swapBee, reserveBee, reserveHoney);

    p.expectedBeePull = _oracleBeePullAmount(p.paidUsd);
    uint256 cappedPull = _cappedBeePull(p.expectedBeePull);
    // HIP-45: quote bank min against post-LP reserves when reserve quotation is active.
    (uint256 postBee, uint256 postHoney) =
      _simulatePostLpReserves(lpBee, swapBee, reserveBee, reserveHoney);
    p.minBankHoneyOut = _bankMinHoneyOut(cappedPull, postBee, postHoney);
  }

  /// @notice Deposit BNB. Scheme B: credit principal to BEE value received; HONEY mins reserve- or oracle-based.
  function contribute() external payable whenNotPaused nonReentrant {
    uint256 bnbAmount = msg.value;
    if (bnbAmount == 0) revert ZeroAmount();

    HoneyPositionRegistry.Position memory pos = positionRegistry.getPosition(msg.sender);
    if (pos.permanentlyBanned) revert PermanentlyBanned();
    if (pos.insuranceRequestAt != 0) revert InsuranceRequestPending();
    if (!referral.isBound(msg.sender)) revert ReferrerNotBound();

    uint256 paidUsd = _consultDepositUsd(bnbAmount);
    if (paidUsd < config.minContributeUsd()) revert BelowMinUsd();

    // Daily limits count paid USD (not credited).
    _enforceLimits(msg.sender, paidUsd);

    uint256 insuranceBnb = (bnbAmount * HoneyConstants.BNB_INSURANCE_BPS) / HoneyConstants.BPS;
    uint256 insuranceUsd = _consultDepositUsd(insuranceBnb);
    uint256 buyBnb = bnbAmount - insuranceBnb;
    uint256 buyUsd = _consultDepositUsd(buyBnb);

    bool isFirstDeposit = pos.insuredTotal == 0;
    if (isFirstDeposit) {
      insuranceVault.deposit{value: insuranceBnb}();
    } else {
      insuranceVault.depositSurplus{value: insuranceBnb}();
    }

    uint256 refPrice = _beeUsdPrice();
    uint256 expectedBee = _usdToTokenAmount(buyUsd, refPrice);
    // Hard abort: >10% shortfall vs 24h TWAP expectation.
    uint256 minBeeOut =
      (expectedBee * (HoneyConstants.BPS - HoneyConstants.CONTRIBUTE_BEE_ABORT_BPS)) / HoneyConstants.BPS;
    uint256 beeBought = _swapBnbForBee(buyBnb, minBeeOut);

    uint256 creditedUsd = _creditedUsd(paidUsd, expectedBee, beeBought, refPrice);

    _splitPurchasedBee(beeBought);
    // HIP-03: BeeBank pull sized from paidUsd / oracle TWAP.
    _pullBeeBankBuyback(paidUsd);

    uint256 positionId = positionRegistry.recordContribute(
      IHoneyPositionRegistry.RecordContributeParams({
        user: msg.sender,
        depositUsd: creditedUsd,
        paidUsd: paidUsd,
        insuranceBnb: insuranceBnb,
        insuranceUsd: insuranceUsd,
        isFirstDeposit: isFirstDeposit
      })
    );

    emit Contributed(
      msg.sender, bnbAmount, paidUsd, creditedUsd, beeBought, positionId, isFirstDeposit
    );
  }

  function _consultDepositUsd(uint256 bnbAmount) internal view returns (uint256 depositUsd) {
    IHoneyPriceOracle oracle = priceOracle;
    if (address(oracle) == address(0)) revert OracleNotConfigured();
    depositUsd = oracle.consultBnbUsd(bnbAmount);
  }

  function _beeUsdPrice() internal view returns (uint256) {
    IHoneyPriceOracle oracle = priceOracle;
    if (address(oracle) == address(0)) revert OracleNotConfigured();
    return oracle.getBeeUsdPrice();
  }

  function _honeyUsdPrice() internal view returns (uint256) {
    IHoneyPriceOracle oracle = priceOracle;
    if (address(oracle) == address(0)) revert OracleNotConfigured();
    return oracle.getHoneyUsdPrice();
  }

  /// @dev Convert 1e18-USD notional to 18-decimal token wei at `tokenUsdPrice` (1e18 USD per whole token).
  function _usdToTokenAmount(uint256 usdAmount, uint256 tokenUsdPrice) internal pure returns (uint256) {
    if (tokenUsdPrice == 0) revert OracleNotConfigured();
    return (usdAmount * 1 ether) / tokenUsdPrice;
  }

  /// @dev Scheme B: cut credited principal for BEE shortfall beyond the 1% grace band.
  function _creditedUsd(
    uint256 paidUsd,
    uint256 expectedBee,
    uint256 beeOut,
    uint256 refPrice
  ) internal pure returns (uint256) {
    if (beeOut >= expectedBee) return paidUsd;

    uint256 shortfall = expectedBee - beeOut;
    uint256 maxShortfall = (expectedBee * HoneyConstants.CONTRIBUTE_BEE_ABORT_BPS) / HoneyConstants.BPS;
    if (shortfall > maxShortfall) revert InsufficientBeeOut();

    uint256 grace = (expectedBee * HoneyConstants.CONTRIBUTE_BEE_GRACE_BPS) / HoneyConstants.BPS;
    if (shortfall <= grace) return paidUsd;

    uint256 cutUsd = ((shortfall - grace) * refPrice) / 1 ether;
    if (cutUsd >= paidUsd) return 0;
    return paidUsd - cutUsd;
  }

  /// @dev HONEY minOut: reserve quote × 90% when buying disabled; oracle × 95% when enabled.
  function _minHoneyOutForBee(uint256 beeAmount) internal view returns (uint256) {
    (uint256 reserveBee, uint256 reserveHoney) = _effectivePairReserves();
    return _minHoneyOutForBeeWithReserves(beeAmount, reserveBee, reserveHoney);
  }

  function _minHoneyOutForBeeWithReserves(uint256 beeAmount, uint256 reserveBee, uint256 reserveHoney)
    internal
    view
    returns (uint256)
  {
    if (beeAmount == 0) return 0;

    if (_honeyBuyingEnabled()) {
      IHoneyPriceOracle oracle = priceOracle;
      if (address(oracle) == address(0)) revert OracleNotConfigured();
      uint256 beeUsd = oracle.consultBeeUsd(beeAmount);
      uint256 expectedHoney = _usdToTokenAmount(beeUsd, _honeyUsdPrice());
      return (expectedHoney * (HoneyConstants.BPS - HoneyConstants.CONTRIBUTE_HONEY_ORACLE_SLIPPAGE_BPS))
        / HoneyConstants.BPS;
    }

    uint256 quoted = _getAmountOut(beeAmount, reserveBee, reserveHoney);
    return (quoted * (HoneyConstants.BPS - HoneyConstants.CONTRIBUTE_HONEY_RESERVE_SLIPPAGE_BPS))
      / HoneyConstants.BPS;
  }

  /// @dev Direct call — production HoneyToken always exposes `buyingEnabled`.
  ///      Test honey mocks must implement the same getter (default false).
  function _honeyBuyingEnabled() internal view returns (bool) {
    return IHoneyBuyingGate(address(honeyToken)).buyingEnabled();
  }

  /// @dev Official HONEY/BEE pair, or address(0) if unwired.
  function _honeyBeePair() internal view returns (address) {
    if (address(v2Router) == address(0)) return address(0);
    address factoryAddr = v2Router.factory();
    if (factoryAddr == address(0)) return address(0);
    return IPancakeFactory(factoryAddr).getPair(address(beeToken), address(honeyToken));
  }

  /// @dev HIP-42: effective reserves = max(stored, balanceOf(pair)) per side.
  function _effectivePairReserves() internal view returns (uint256 reserveBee, uint256 reserveHoney) {
    address pair = _honeyBeePair();
    if (pair == address(0)) revert HoneyPairNotConfigured();

    (uint112 reserve0, uint112 reserve1,) = IPancakePair(pair).getReserves();
    address token0 = IPancakePair(pair).token0();
    uint256 storedBee;
    uint256 storedHoney;
    if (token0 == address(beeToken)) {
      storedBee = uint256(reserve0);
      storedHoney = uint256(reserve1);
    } else {
      storedBee = uint256(reserve1);
      storedHoney = uint256(reserve0);
    }

    uint256 balBee = beeToken.balanceOf(pair);
    uint256 balHoney = honeyToken.balanceOf(pair);
    reserveBee = balBee > storedBee ? balBee : storedBee;
    reserveHoney = balHoney > storedHoney ? balHoney : storedHoney;
    if (reserveBee == 0 || reserveHoney == 0) revert HoneyPairNotConfigured();
  }

  /// @dev Uniswap V2 getAmountOut with Pancake 0.25% fee from effective pair reserves.
  function _quoteV2HoneyOut(uint256 beeIn) internal view returns (uint256) {
    (uint256 reserveBee, uint256 reserveHoney) = _effectivePairReserves();
    return _getAmountOut(beeIn, reserveBee, reserveHoney);
  }

  function _getAmountOut(uint256 beeIn, uint256 reserveBee, uint256 reserveHoney)
    internal
    pure
    returns (uint256)
  {
    if (beeIn == 0 || reserveBee == 0 || reserveHoney == 0) return 0;
    // amountOut = amountIn * 9975 * reserveOut / (reserveIn * 10000 + amountIn * 9975)
    uint256 amountInWithFee = beeIn * 9975;
    uint256 numerator = amountInWithFee * reserveHoney;
    uint256 denominator = reserveBee * 10000 + amountInWithFee;
    return numerator / denominator;
  }

  /// @dev Simulate reserves after LP zap + balanced add (HIP-45 preview).
  function _simulatePostLpReserves(
    uint256 lpBee,
    uint256 swapBee,
    uint256 reserveBee,
    uint256 reserveHoney
  ) internal pure returns (uint256 postBee, uint256 postHoney) {
    if (lpBee == 0 || swapBee == 0 || swapBee >= lpBee) {
      return (reserveBee, reserveHoney);
    }
    uint256 honeyOut = _getAmountOut(swapBee, reserveBee, reserveHoney);
    uint256 midBee = reserveBee + swapBee;
    uint256 midHoney = reserveHoney - honeyOut;
    if (midBee == 0 || midHoney == 0) return (midBee, midHoney);

    uint256 beeForLp = lpBee - swapBee;
    uint256 honeyOptimal = (beeForLp * midHoney) / midBee;
    uint256 beeUsed;
    uint256 honeyUsed;
    if (honeyOptimal <= honeyOut) {
      beeUsed = beeForLp;
      honeyUsed = honeyOptimal;
    } else {
      beeUsed = (honeyOut * midBee) / midHoney;
      honeyUsed = honeyOut;
    }
    return (midBee + beeUsed, midHoney + honeyUsed);
  }

  function _cappedBeePull(uint256 requestedPull) internal view returns (uint256 cappedPull) {
    cappedPull = requestedPull;
    uint256 available = beeBank.bankBalance();
    uint256 remainingCap = beeBank.remainingMonthlyCap();
    if (available < cappedPull) cappedPull = available;
    if (remainingCap < cappedPull) cappedPull = remainingCap;
  }

  /// @dev HIP-44: bank min is 0 when pull is dust / non-executable.
  function _bankMinHoneyOut(uint256 beePull, uint256 reserveBee, uint256 reserveHoney)
    internal
    view
    returns (uint256)
  {
    if (!_isExecutableBankPull(beePull, reserveBee, reserveHoney)) return 0;
    return _minHoneyOutForBeeWithReserves(beePull, reserveBee, reserveHoney);
  }

  function _isExecutableBankPull(uint256 beePull, uint256 reserveBee, uint256 reserveHoney)
    internal
    view
    returns (bool)
  {
    if (beePull == 0 || beePull < HoneyConstants.MIN_BANK_PULL) return false;
    if (_getAmountOut(beePull, reserveBee, reserveHoney) == 0) return false;
    if (_minHoneyOutForBeeWithReserves(beePull, reserveBee, reserveHoney) == 0) return false;
    return true;
  }

  /// @dev Oracle USD allocation for BeeBank pull, converted to BEE wei (before inventory/cap).
  function _oracleBeePullAmount(uint256 depositUsd) internal view returns (uint256) {
    uint256 pullBps = beeBank.pullBps();
    if (pullBps == 0) return 0;
    uint256 beeBankUsd = (depositUsd * pullBps) / HoneyConstants.BPS;
    if (beeBankUsd == 0) return 0;
    return _usdToTokenAmount(beeBankUsd, _beeUsdPrice());
  }

  /// @dev Enforces ADM-012 limits via HoneyConfig when enabled (per-day, GMT+8).
  function _enforceLimits(address user, uint256 depositUsd) internal {
    if (!config.limitsEnabled()) return;
    config.recordDailyDeposit(user, depositUsd);
  }

  /// @dev Route purchased BEE: 60% LP inject, 5% staking pool, 5% jelly pool.
  function _splitPurchasedBee(uint256 beeBought) internal {
    uint256 lpBee = (beeBought * BEE_LP_PART) / BEE_PARTS;
    uint256 stakeBee = (beeBought * BEE_STAKE_PART) / BEE_PARTS;
    uint256 jellyBee = beeBought - lpBee - stakeBee;

    _forwardBee(address(stakingPool), stakeBee);
    _forwardBee(address(jellyPool), jellyBee);
    _injectLp(lpBee);
  }

  /// @dev Reserve-/fee-aware BEE→HONEY zap, add liquidity, burn LP, forward dust to Reserve.
  function _injectLp(uint256 lpBee) internal {
    if (lpBee == 0) return;
    if (address(v2Router) == address(0)) revert ZeroAddress();

    // HIP-42: reconcile pair balances before sizing the supporting-fee zap.
    address pair = _honeyBeePair();
    if (pair == address(0)) revert HoneyPairNotConfigured();
    IPancakePair(pair).sync();

    uint256 swapBee = _optimalBeeToSwap(lpBee);
    uint256 beeForLp = lpBee - swapBee;
    uint256 minLpHoneyOut = _minHoneyOutForBee(swapBee);

    beeToken.forceApprove(address(v2Router), lpBee);

    address[] memory path = new address[](2);
    path[0] = address(beeToken);
    path[1] = address(honeyToken);

    uint256 honeyBefore = honeyToken.balanceOf(address(this));
    v2Router.swapExactTokensForTokensSupportingFeeOnTransferTokens(
      swapBee, minLpHoneyOut, path, address(this), block.timestamp + 300
    );
    uint256 honeyBal = honeyToken.balanceOf(address(this)) - honeyBefore;
    if (honeyBal < minLpHoneyOut) revert InsufficientHoneyOut();

    beeToken.forceApprove(address(v2Router), beeForLp);
    honeyToken.forceApprove(address(v2Router), honeyBal);

    uint256 minBeeAdd = (beeForLp * 9900) / HoneyConstants.BPS;
    uint256 minHoneyAdd = (honeyBal * 9900) / HoneyConstants.BPS;
    v2Router.addLiquidity(
      address(beeToken),
      address(honeyToken),
      beeForLp,
      honeyBal,
      minBeeAdd,
      minHoneyAdd,
      LP_BURN_ADDRESS,
      block.timestamp + 300
    );

    _forwardLpDust();
  }

  /// @notice Preview of reserve-/fee-aware BEE amount swapped before addLiquidity (HIP-10).
  function previewOptimalBeeToSwap(uint256 lpBee) external view returns (uint256) {
    return _optimalBeeToSwap(lpBee);
  }

  function _optimalBeeToSwap(uint256 lpBee) internal view returns (uint256) {
    if (lpBee < 2) return lpBee / 2;
    address pair = _honeyBeePair();
    if (pair == address(0)) return lpBee / 2;

    (uint256 reserveBee,) = _effectivePairReserves();
    return _optimalBeeToSwapWithReserve(lpBee, reserveBee);
  }

  function _optimalBeeToSwapWithReserve(uint256 lpBee, uint256 reserveBee) internal pure returns (uint256) {
    if (lpBee < 2 || reserveBee == 0) return lpBee / 2;
    return _optimalSwapAmount(lpBee, reserveBee);
  }

  /// @dev Optimal BEE→HONEY swap for balanced V2 add with Pancake 0.25% fee (9975/10000).
  ///      swap = (sqrt(r*(r*399000625 + a*399000000)) - r*19975) / 19950
  function _optimalSwapAmount(uint256 amountIn, uint256 reserveIn) internal pure returns (uint256) {
    if (amountIn < 2 || reserveIn == 0) return amountIn / 2;
    if (amountIn > type(uint112).max || reserveIn > type(uint112).max) {
      return amountIn / 2;
    }

    uint256 swapAmount = (
      Math.sqrt(reserveIn * (reserveIn * 399000625 + amountIn * 399000000)) - reserveIn * 19975
    ) / 19950;
    if (swapAmount == 0 || swapAmount >= amountIn) {
      return amountIn / 2;
    }
    return swapAmount;
  }

  /// @dev LP residuals: BEE → BeeBank (ops inventory); HONEY → Reserve. Never strand BEE in Reserve.
  function _forwardLpDust() internal {
    uint256 beeDust = beeToken.balanceOf(address(this));
    if (beeDust > 0) {
      beeToken.safeTransfer(address(beeBank), beeDust);
    }

    address reserve_ = beeBank.reserve();
    if (reserve_ == address(0)) return;
    uint256 honeyDust = honeyToken.balanceOf(address(this));
    if (honeyDust > 0) {
      honeyToken.safeTransfer(reserve_, honeyDust);
    }
  }

  function _forwardBee(address to, uint256 amount) internal {
    if (amount == 0) return;
    beeToken.forceApprove(to, amount);
    if (to == address(stakingPool)) {
      stakingPool.depositBee(amount);
    } else {
      jellyPool.depositBee(amount);
    }
  }

  /// @dev Pull oracle-valued BEE from ops bank and swap to Reserve HONEY (HIP-03).
  ///      HIP-44: skip dust / non-executable pulls instead of reverting contribute.
  function _pullBeeBankBuyback(uint256 paidUsd) internal {
    uint256 requestedPull = _oracleBeePullAmount(paidUsd);
    if (requestedPull == 0) return;

    uint256 beePull = _cappedBeePull(requestedPull);
    if (beePull == 0) return;

    (uint256 reserveBee, uint256 reserveHoney) = _effectivePairReserves();
    if (!_isExecutableBankPull(beePull, reserveBee, reserveHoney)) return;

    uint256 minHoneyOut = _minHoneyOutForBeeWithReserves(beePull, reserveBee, reserveHoney);
    beeBank.pullAndBuyback(beePull, minHoneyOut);
  }

  /// @dev Pancake V2 or V3 BNB → BEE; `minBeeOut` is the Scheme B 10% abort floor.
  function _swapBnbForBee(uint256 bnbAmount, uint256 minBeeOut) internal returns (uint256 beeOut) {
    if (useV3Router && address(v3Router) != address(0)) {
      beeOut = _swapBnbForBeeV3(bnbAmount, minBeeOut);
    } else {
      if (address(v2Router) == address(0)) revert ZeroAddress();
      address[] memory path = new address[](2);
      path[0] = v2Router.WETH();
      path[1] = address(beeToken);
      uint256 before = beeToken.balanceOf(address(this));
      v2Router.swapExactETHForTokensSupportingFeeOnTransferTokens{value: bnbAmount}(
        minBeeOut, path, address(this), block.timestamp + 300
      );
      beeOut = beeToken.balanceOf(address(this)) - before;
    }
    if (beeOut == 0 || beeOut < minBeeOut) revert InsufficientBeeOut();
  }

  /// @dev Wrap then V3 swap. IncompleteSwap compares post-swap WBNB to the pre-wrap
  ///      baseline so preexisting donated WBNB cannot DoS contributions (HIP-38).
  function _swapBnbForBeeV3(uint256 bnbAmount, uint256 minBeeOut) internal returns (uint256 beeOut) {
    address wbnbAddr = v3Router.WETH9();
    IWBNB wbnb = IWBNB(wbnbAddr);
    uint256 wbnbBefore = IERC20(wbnbAddr).balanceOf(address(this));
    wbnb.deposit{value: bnbAmount}();
    IERC20(wbnbAddr).forceApprove(address(v3Router), bnbAmount);

    uint256 before = beeToken.balanceOf(address(this));
    v3Router.exactInputSingle(
      IPancakeV3SwapRouter.ExactInputSingleParams({
        tokenIn: wbnbAddr,
        tokenOut: address(beeToken),
        fee: v3PoolFee,
        recipient: address(this),
        deadline: block.timestamp + 300,
        amountIn: bnbAmount,
        amountOutMinimum: minBeeOut,
        sqrtPriceLimitX96: 0
      })
    );
    beeOut = beeToken.balanceOf(address(this)) - before;

    // Reject partial fills of *this* swap only; tolerate unrelated preexisting WBNB.
    if (IERC20(wbnbAddr).balanceOf(address(this)) != wbnbBefore) {
      IERC20(wbnbAddr).forceApprove(address(v3Router), 0);
      revert IncompleteSwap();
    }
  }
}
