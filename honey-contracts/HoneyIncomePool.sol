// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyProtocolDay} from "./libraries/HoneyProtocolDay.sol";
import {IHoneyPositionRegistry} from "./interfaces/IHoneyPositionRegistry.sol";
import {HoneyInsuranceVault} from "./HoneyInsuranceVault.sol";
import {HoneyOperatorIncome} from "./HoneyOperatorIncome.sol";
import {HoneyOperableWithEmergency} from "./HoneyOperableWithEmergency.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";
import {HoneyReserve} from "./HoneyReserve.sol";
import {IHoneyRoyalJellyFee} from "./interfaces/IHoneyRoyalJellyFee.sol";

/// @title HoneyIncomePool
/// @notice CTR-015 — EIP-712 on-chain withdraw for HONEY, Royal Jelly BEE, and staking BEE.
/// @dev There is **no on-chain claim step**. Off-chain BAT-021 releases due `pending_income`
///      into **separate member wallets** per balance type, then signs withdraw.
///      Ordinary daily HONEY withdraws are capped at
///      `dailyCapMultiplier × max(Reserve release over last 7 GMT+8 days)` (HIP-40).
///      Jelly-backed HONEY (`jellyHoneyPortion`) is float-gated only and skips the Reserve day gate.
///      A-tier wiring freezes via `lockWiring()`. Emergency withdraw cannot touch HONEY/BEE/BNB.
contract HoneyIncomePool is HoneyOperableWithEmergency, Pausable, EIP712, HoneyWiringLock {
  using SafeERC20 for IERC20;

  bytes32 private constant WITHDRAW_HONEY_TYPEHASH = keccak256(
    "WithdrawHoney(address wallet,uint256 withdrawalId,uint256 amount,uint256 maxWithdrawable,uint256 feeAmount,uint256 uncappedUsd,uint256 jellyHoneyPortion,uint256 usdValue,uint256 expiryBlock)"
  );
  bytes32 private constant WITHDRAW_JELLY_BEE_TYPEHASH = keccak256(
    "WithdrawJellyBee(address wallet,uint256 withdrawalId,uint256 amount,uint256 maxWithdrawable,uint256 usdValue,uint256 expiryBlock)"
  );
  bytes32 private constant WITHDRAW_STAKING_BEE_TYPEHASH = keccak256(
    "WithdrawStakingBee(address wallet,uint256 withdrawalId,uint256 amount,uint256 maxWithdrawable,uint256 usdValue,uint256 expiryBlock)"
  );

  IERC20 public immutable honeyToken;
  IERC20 public immutable beeToken;

  address public signerAddress;
  /// @notice HoneyOperatorIncome that receives 10% of HONEY withdraw fee via `deposit`.
  HoneyOperatorIncome public opsFeeWallet;
  address public royalJellyPool; // receives 10% of HONEY withdraw fee (HONEY, not BEE)
  address public stakingPool; // CTR-012 — daily 1% reward release / unused sweep
  IHoneyPositionRegistry public positionRegistry;
  HoneyInsuranceVault public insuranceVault;
  /// @notice CTR-006 — source of per-day release amounts for the ordinary HONEY withdraw cap.
  HoneyReserve public reserve;

  /// @notice Multiplier on the 7-day max Reserve release; ordinary daily gross ≤ multiplier × maxR.
  uint256 public dailyCapMultiplier = 3;
  /// @notice Timelock (or equivalent) authorized to **increase** `dailyCapMultiplier` (HIP-29).
  /// @dev Decreases remain `onlyOwner` (ops multisig) for immediate incident response.
  address public dailyCapIncreaseAdmin;
  mapping(uint256 => uint256) public dailyHoneyWithdrawn;

  /// @notice Unspent CTR-013 BEE still held for jelly / leader withdraws.
  uint256 public jellyBeeFloat;
  /// @notice Unspent CTR-013 HONEY still held for jelly / leader withdraws.
  uint256 public jellyHoneyFloat;
  /// @notice Unspent CTR-012 staking reward BEE still held for staking withdraws.
  uint256 public stakingBeeFloat;

  mapping(address => bool) public authorizedFunders; // typically HoneyEscrow
  mapping(address => uint256) public totalHoneyWithdrawn; // cumulative gross HONEY per wallet
  mapping(address => uint256) public totalJellyBeeWithdrawn;
  mapping(address => uint256) public totalStakingBeeWithdrawn;
  mapping(uint256 => bool) public usedHoneyWithdrawalIds;
  mapping(uint256 => bool) public usedJellyBeeWithdrawalIds;
  mapping(uint256 => bool) public usedStakingBeeWithdrawalIds;

  event SignerUpdated(address indexed previousSigner, address indexed newSigner);
  event FunderUpdated(address indexed funder, bool enabled);
  event OpsFeeWalletUpdated(address indexed previousWallet, address indexed newWallet);
  event RoyalJellyPoolUpdated(address indexed previousPool, address indexed newPool);
  event StakingPoolUpdated(address indexed previousPool, address indexed newPool);
  event PositionRegistryUpdated(address indexed positionRegistry);
  event InsuranceVaultUpdated(address indexed insuranceVault);
  event ReserveUpdated(address indexed previousReserve, address indexed newReserve);
  event DailyCapIncreaseAdminUpdated(address indexed previousAdmin, address indexed newAdmin);
  event DailyCapMultiplierUpdated(uint256 previousMultiplier, uint256 newMultiplier);
  event JellyReleaseReceived(uint256 beeAmount, uint256 honeyAmount);
  event StakingReleaseReceived(uint256 beeAmount);
  event HoneyWithdrawn(
    uint256 indexed withdrawalId,
    address indexed member,
    uint256 grossAmount,
    uint256 netAmount,
    uint256 jellyFee,
    uint256 opsFee,
    uint256 usdValue,
    uint256 uncappedUsd,
    uint256 newTotalWithdrawn
  );
  event JellyBeeWithdrawn(
    uint256 indexed withdrawalId,
    address indexed member,
    uint256 amount,
    uint256 usdValue,
    uint256 newTotalWithdrawn
  );
  event StakingBeeWithdrawn(
    uint256 indexed withdrawalId,
    address indexed member,
    uint256 amount,
    uint256 usdValue,
    uint256 newTotalWithdrawn
  );
  event JellyRemainderReturned(uint256 beeAmount, uint256 honeyAmount);
  event StakingRemainderReturned(uint256 beeAmount);
  event ExhaustedCoverageReleaseFailed(address indexed user);
  event Funded(address indexed funder, address indexed token, uint256 amount);

  error Unauthorized();
  error SignerNotConfigured();
  error SignatureExpired();
  error WithdrawalIdUsed();
  error ExceedsMaxWithdrawal();
  error InvalidSignature();
  error InvalidFeeAmount();
  error InvalidUncappedUsd();
  error InvalidJellyHoneyPortion();
  error FeeRecipientsNotConfigured();
  error InsuranceFinalized();
  error NotRoyalJellyPool();
  error NotStakingPool();
  error NotContract();
  error ExceedsFloat();
  error ZeroUsdValue();
  error ProtectedToken();
  error DailyWithdrawCapExceeded();
  error ReserveNotConfigured();
  error DayNotReleased();
  error InvalidMultiplier();
  error NotDailyCapIncreaseAdmin();
  error InsufficientOrdinaryHoney();
  error BeePrefundUnsupported();

  /// @notice Calldata for `withdrawHoney` (wraps ≥5 args to avoid stack-too-deep).
  struct WithdrawHoneyParams {
    uint256 amount;
    uint256 maxWithdrawable;
    uint256 feeAmount;
    uint256 uncappedUsd;
    uint256 jellyHoneyPortion;
    uint256 usdValue;
    uint256 expiryBlock;
    uint256 withdrawalId;
    bytes signature;
  }

  /// @notice Calldata for jelly/staking BEE withdraws (wraps ≥5 args).
  struct WithdrawBeeParams {
    uint256 amount;
    uint256 maxWithdrawable;
    uint256 usdValue;
    uint256 expiryBlock;
    uint256 withdrawalId;
    bytes signature;
  }

  modifier onlyFunder() {
    if (!authorizedFunders[msg.sender]) revert Unauthorized();
    _;
  }

  constructor(address honeyToken_, address beeToken_, address owner_)
    HoneyOperableWithEmergency(owner_)
    EIP712("HoneyIncomePool", "7")
  {
    if (honeyToken_ == address(0) || beeToken_ == address(0)) revert ZeroAddress();
    honeyToken = IERC20(honeyToken_);
    beeToken = IERC20(beeToken_);
  }

  function lockWiring() external onlyOwner {
    _lockWiring();
  }

  /// @notice ADM-004 — rotate EIP-712 withdraw signer (owner only; high privilege, no timelock).
  function setSignerAddress(address newSigner) external onlyOwner {
    if (newSigner == address(0)) revert ZeroAddress();
    address previous = signerAddress;
    signerAddress = newSigner;
    emit SignerUpdated(previous, newSigner);
  }

  function setAuthorizedFunder(address funder, bool enabled) external onlyOwner whenWiringUnlocked {
    authorizedFunders[funder] = enabled;
    emit FunderUpdated(funder, enabled);
  }

  /// @notice Ops fee destination — must be a deployed `HoneyOperatorIncome` (A-tier).
  function setOpsFeeWallet(address wallet) external onlyOwner whenWiringUnlocked {
    if (wallet == address(0)) revert ZeroAddress();
    if (wallet.code.length == 0) revert NotContract();
    address previous = address(opsFeeWallet);
    opsFeeWallet = HoneyOperatorIncome(payable(wallet));
    emit OpsFeeWalletUpdated(previous, wallet);
  }

  function setRoyalJellyPool(address pool) external onlyOwner whenWiringUnlocked {
    if (pool == address(0)) revert ZeroAddress();
    address previous = royalJellyPool;
    royalJellyPool = pool;
    emit RoyalJellyPoolUpdated(previous, pool);
  }

  function setStakingPool(address pool) external onlyOwner whenWiringUnlocked {
    if (pool == address(0)) revert ZeroAddress();
    address previous = stakingPool;
    stakingPool = pool;
    emit StakingPoolUpdated(previous, pool);
  }

  /// @notice Wire CTR-014 for insurance `withdrawnUsd` tracking, 3× position cap, and post-48h lock.
  function setPositionRegistry(address registry_) external onlyOwner whenWiringUnlocked {
    if (registry_ == address(0)) revert ZeroAddress();
    positionRegistry = IHoneyPositionRegistry(registry_);
    emit PositionRegistryUpdated(registry_);
  }

  /// @notice Wire CTR-008 so exhausted coverage can auto-forward reserved insurance BNB.
  function setInsuranceVault(address vault_) external onlyOwner whenWiringUnlocked {
    if (vault_ == address(0)) revert ZeroAddress();
    insuranceVault = HoneyInsuranceVault(payable(vault_));
    emit InsuranceVaultUpdated(vault_);
  }

  /// @notice Wire CTR-006 for the daily HONEY withdraw cap.
  function setReserve(address reserve_) external onlyOwner whenWiringUnlocked {
    if (reserve_ == address(0)) revert ZeroAddress();
    address previous = address(reserve);
    reserve = HoneyReserve(reserve_);
    emit ReserveUpdated(previous, reserve_);
  }

  /// @notice Wire the Timelock (or other delayed admin) that may raise `dailyCapMultiplier` (HIP-29).
  /// @dev A-tier: freezes with `lockWiring()` so the D-tier ops owner cannot later re-point
  ///      `dailyCapIncreaseAdmin` to itself and bypass the Timelock increase path.
  function setDailyCapIncreaseAdmin(address admin_) external onlyOwner whenWiringUnlocked {
    address previous = dailyCapIncreaseAdmin;
    dailyCapIncreaseAdmin = admin_;
    emit DailyCapIncreaseAdminUpdated(previous, admin_);
  }

  /// @notice Update daily ordinary HONEY withdraw cap multiplier.
  /// @dev Decrease (or no-op equal): `onlyOwner` (ops multisig) — immediate.
  ///      Increase: only `dailyCapIncreaseAdmin` (48h Timelock, frozen at wiring lock) and
  ///      ≤ `MAX_DAILY_CAP_MULTIPLIER`.
  function setDailyCapMultiplier(uint256 multiplier) external {
    if (multiplier == 0 || multiplier > HoneyConstants.MAX_DAILY_CAP_MULTIPLIER) {
      revert InvalidMultiplier();
    }
    uint256 previous = dailyCapMultiplier;
    if (multiplier < previous) {
      _checkOwner();
    } else if (multiplier > previous) {
      if (msg.sender != dailyCapIncreaseAdmin) revert NotDailyCapIncreaseAdmin();
    } else {
      return;
    }
    dailyCapMultiplier = multiplier;
    emit DailyCapMultiplierUpdated(previous, multiplier);
  }

  /// @notice Recover mis-sent ERC20 — cannot withdraw HONEY or BEE.
  function emergencyWithdraw(address token, address recipient, uint256 amount)
    external
    override
    onlyOwner
    nonReentrant
  {
    if (token == address(honeyToken) || token == address(beeToken)) revert ProtectedToken();
    _emergencyWithdrawToken(token, recipient, amount);
  }

  /// @notice Native BNB emergency withdraw disabled.
  function emergencyWithdrawBnb(address, uint256) external pure override {
    revert ProtectedToken();
  }

  /// @notice Escrow (or admin) prefunds HONEY for member withdrawals (not jelly/staking float).
  /// @dev BEE prefunding is unsupported (HIP-19): Jelly/Staking BEE must enter via release paths.
  function fund(address token, uint256 amount) external onlyFunder {
    if (amount == 0) revert ZeroAmount();
    if (token == address(beeToken)) revert BeePrefundUnsupported();
    if (token != address(honeyToken)) revert ProtectedToken();
    IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
    emit Funded(msg.sender, token, amount);
  }

  /// @notice CTR-013 daily release — pull BEE/HONEY and credit jelly floats.
  function receiveJellyRelease(uint256 beeAmount, uint256 honeyAmount) external nonReentrant {
    if (msg.sender != royalJellyPool) revert NotRoyalJellyPool();
    if (beeAmount == 0 && honeyAmount == 0) revert ZeroAmount();
    if (beeAmount > 0) {
      beeToken.safeTransferFrom(msg.sender, address(this), beeAmount);
      jellyBeeFloat += beeAmount;
    }
    if (honeyAmount > 0) {
      honeyToken.safeTransferFrom(msg.sender, address(this), honeyAmount);
      jellyHoneyFloat += honeyAmount;
    }
    emit JellyReleaseReceived(beeAmount, honeyAmount);
  }

  /// @notice CTR-012 daily release — pull staking reward BEE and credit staking float.
  function receiveStakingRelease(uint256 beeAmount) external nonReentrant {
    if (msg.sender != stakingPool) revert NotStakingPool();
    if (beeAmount == 0) revert ZeroAmount();
    beeToken.safeTransferFrom(msg.sender, address(this), beeAmount);
    stakingBeeFloat += beeAmount;
    emit StakingReleaseReceived(beeAmount);
  }

  /// @notice Withdraw HONEY; 20% fee split 10% jelly pool + 10% ops (enforced on-chain).
  /// @dev `p.amount` is gross HONEY (before fee). `p.maxWithdrawable` is the cumulative gross
  ///      cap signed by backend (BAT-021). `p.uncappedUsd` is credit-time USD excluded from
  ///      the 3× cap (system-account grants; ≤ usdValue). `p.jellyHoneyPortion` is gross HONEY
  ///      sourced from CTR-013 float (≤ amount, ≤ jellyHoneyFloat). `p.usdValue` is credit-time
  ///      USD of `amount` (signed; used for 3× + insurance meters).
  function withdrawHoney(WithdrawHoneyParams calldata p)
    external
    whenNotPaused
    nonReentrant
  {
    _verifyHoneyWithdraw(p);
    (uint256 netAmount, uint256 jellyFee, uint256 opsFee) = _applyHoneyWithdraw(p);
    honeyToken.safeTransfer(msg.sender, netAmount);
    _routeHoneyFees(jellyFee, opsFee);
    _emitHoneyWithdrawn(p, netAmount, jellyFee, opsFee);
  }

  /// @notice Withdraw Royal Jelly BEE — no fee; entire USD excluded from the 3× principal cap.
  /// @dev Off-chain jelly BEE lives in a separate member wallet (`balance_type=BJ`).
  function withdrawJellyBee(WithdrawBeeParams calldata p)
    external
    whenNotPaused
    nonReentrant
  {
    _verifyBeeWithdraw(p, WITHDRAW_JELLY_BEE_TYPEHASH, usedJellyBeeWithdrawalIds[p.withdrawalId]);
    uint256 withdrawn = totalJellyBeeWithdrawn[msg.sender];
    if (withdrawn + p.amount > p.maxWithdrawable) revert ExceedsMaxWithdrawal();
    uint256 float_ = jellyBeeFloat;
    if (p.amount > float_) revert ExceedsFloat();
    unchecked {
      jellyBeeFloat = float_ - p.amount;
      totalJellyBeeWithdrawn[msg.sender] = withdrawn + p.amount;
    }
    usedJellyBeeWithdrawalIds[p.withdrawalId] = true;
    _recordIncomeWithdrawal(msg.sender, p.usdValue, p.usdValue);
    beeToken.safeTransfer(msg.sender, p.amount);
    emit JellyBeeWithdrawn(
      p.withdrawalId, msg.sender, p.amount, p.usdValue, totalJellyBeeWithdrawn[msg.sender]
    );
  }

  /// @notice Withdraw staking-pool dividend BEE — no fee; entire USD is excluded from the 3× cap.
  /// @dev Off-chain staking BEE lives in a separate member wallet (`balance_type=BS`).
  function withdrawStakingBee(WithdrawBeeParams calldata p)
    external
    whenNotPaused
    nonReentrant
  {
    _verifyBeeWithdraw(p, WITHDRAW_STAKING_BEE_TYPEHASH, usedStakingBeeWithdrawalIds[p.withdrawalId]);
    uint256 withdrawn = totalStakingBeeWithdrawn[msg.sender];
    if (withdrawn + p.amount > p.maxWithdrawable) revert ExceedsMaxWithdrawal();
    uint256 float_ = stakingBeeFloat;
    if (p.amount > float_) revert ExceedsFloat();
    unchecked {
      stakingBeeFloat = float_ - p.amount;
      totalStakingBeeWithdrawn[msg.sender] = withdrawn + p.amount;
    }
    usedStakingBeeWithdrawalIds[p.withdrawalId] = true;
    _recordIncomeWithdrawal(msg.sender, p.usdValue, p.usdValue);
    beeToken.safeTransfer(msg.sender, p.amount);
    emit StakingBeeWithdrawn(
      p.withdrawalId, msg.sender, p.amount, p.usdValue, totalStakingBeeWithdrawn[msg.sender]
    );
  }

  /// @notice CTR-013 pulls back undistributed BEE/HONEY after BAT-004 credits.
  /// @dev Only callable by `royalJellyPool` (via `sweepUnused`). Debits jelly floats.
  ///      Not paused: keeper end-of-day sweep must still succeed while withdraws are halted.
  function returnJellyRemainder(uint256 beeAmount, uint256 honeyAmount)
    external
    nonReentrant
  {
    address jelly = royalJellyPool;
    if (msg.sender != jelly) revert NotRoyalJellyPool();
    if (beeAmount > jellyBeeFloat || honeyAmount > jellyHoneyFloat) revert ExceedsFloat();
    unchecked {
      if (beeAmount > 0) jellyBeeFloat -= beeAmount;
      if (honeyAmount > 0) jellyHoneyFloat -= honeyAmount;
    }
    if (beeAmount > 0) beeToken.safeTransfer(jelly, beeAmount);
    if (honeyAmount > 0) honeyToken.safeTransfer(jelly, honeyAmount);
    emit JellyRemainderReturned(beeAmount, honeyAmount);
  }

  /// @notice CTR-012 pulls back undistributed staking BEE after BAT-004 credits.
  /// @dev Only callable by `stakingPool` (via `sweepUnused`). Debits staking float.
  ///      Not paused: keeper end-of-day sweep must still succeed while withdraws are halted.
  function returnStakingRemainder(uint256 beeAmount) external nonReentrant {
    address staking = stakingPool;
    if (msg.sender != staking) revert NotStakingPool();
    if (beeAmount > stakingBeeFloat) revert ExceedsFloat();
    unchecked {
      if (beeAmount > 0) stakingBeeFloat -= beeAmount;
    }
    if (beeAmount > 0) beeToken.safeTransfer(staking, beeAmount);
    emit StakingRemainderReturned(beeAmount);
  }

  /// @notice ADM / CTR-016 Pauser — halt withdraws (owner or operator).
  function pause() external onlyOwnerOrOperator {
    _pause();
  }

  /// @notice ADM / CTR-016 Pauser — resume withdraws (owner or operator).
  function unpause() external onlyOwnerOrOperator {
    _unpause();
  }

  function _routeHoneyFees(uint256 jellyFee, uint256 opsFee) internal {
    if (jellyFee > 0) {
      address jellyPool = royalJellyPool;
      if (jellyPool == address(0)) revert FeeRecipientsNotConfigured();
      honeyToken.forceApprove(jellyPool, jellyFee);
      IHoneyRoyalJellyFee(jellyPool).depositHoneyFee(jellyFee);
    }
    if (opsFee > 0) {
      HoneyOperatorIncome opsWallet = opsFeeWallet;
      if (address(opsWallet) == address(0)) revert FeeRecipientsNotConfigured();
      honeyToken.forceApprove(address(opsWallet), opsFee);
      opsWallet.deposit(address(honeyToken), opsFee);
    }
  }

  function _verifyHoneyWithdraw(WithdrawHoneyParams calldata p) internal view {
    if (p.amount == 0) revert ZeroAmount();
    if (p.usdValue == 0) revert ZeroUsdValue();
    if (p.jellyHoneyPortion > p.amount) revert InvalidJellyHoneyPortion();
    _assertIncomeWithdrawAllowed(msg.sender);
    if (block.number > p.expiryBlock) revert SignatureExpired();
    if (usedHoneyWithdrawalIds[p.withdrawalId]) revert WithdrawalIdUsed();

    uint256 expectedFee = (p.amount * HoneyConstants.HONEY_WITHDRAW_FEE_BPS) / HoneyConstants.BPS;
    if (p.feeAmount != expectedFee) revert InvalidFeeAmount();
    if (p.uncappedUsd > p.usdValue) revert InvalidUncappedUsd();

    address signer = signerAddress;
    if (signer == address(0)) revert SignerNotConfigured();

    bytes32 structHash = keccak256(
      abi.encode(
        WITHDRAW_HONEY_TYPEHASH,
        msg.sender,
        p.withdrawalId,
        p.amount,
        p.maxWithdrawable,
        p.feeAmount,
        p.uncappedUsd,
        p.jellyHoneyPortion,
        p.usdValue,
        p.expiryBlock
      )
    );
    if (ECDSA.recover(_hashTypedDataV4(structHash), p.signature) != signer) {
      revert InvalidSignature();
    }
  }

  function _applyHoneyWithdraw(WithdrawHoneyParams calldata p)
    internal
    returns (uint256 netAmount, uint256 jellyFee, uint256 opsFee)
  {
    uint256 withdrawn = totalHoneyWithdrawn[msg.sender];
    if (withdrawn + p.amount > p.maxWithdrawable) revert ExceedsMaxWithdrawal();

    jellyFee = p.feeAmount / 2;
    opsFee = p.feeAmount - jellyFee;
    netAmount = p.amount - p.feeAmount;

    // HIP-15: ordinary (non-jelly) portion must be covered by balance outside jellyHoneyFloat.
    uint256 jellyPortion = p.jellyHoneyPortion;
    uint256 ordinaryPortion = p.amount - jellyPortion;
    // HIP-40: daily Reserve allowance gates ordinary HONEY only; jelly float is independent.
    _consumeDailyHoneyCap(ordinaryPortion);
    uint256 float_ = jellyHoneyFloat;
    if (jellyPortion > float_) revert ExceedsFloat();
    uint256 honeyBal = honeyToken.balanceOf(address(this));
    if (honeyBal < float_) revert InsufficientOrdinaryHoney();
    if (ordinaryPortion > honeyBal - float_) revert InsufficientOrdinaryHoney();
    if (jellyPortion > 0) {
      unchecked {
        jellyHoneyFloat = float_ - jellyPortion;
      }
    }

    unchecked {
      totalHoneyWithdrawn[msg.sender] = withdrawn + p.amount;
    }
    usedHoneyWithdrawalIds[p.withdrawalId] = true;
    _recordIncomeWithdrawal(msg.sender, p.usdValue, p.uncappedUsd);
  }

  /// @dev Daily ordinary HONEY out ≤ dailyCapMultiplier × max(release over last 7 days).
  ///      Requires today's Reserve release marker before authorizing ordinary withdrawals (HIP-13):
  ///      the day-gate prevents reusing a prior day's allowance, not locking booked HONEY forever.
  ///      Pure jelly-backed HONEY (`ordinaryAmount == 0`) skips this gate (HIP-40).
  function _consumeDailyHoneyCap(uint256 ordinaryAmount) internal {
    if (ordinaryAmount == 0) return;
    HoneyReserve reserve_ = reserve;
    if (address(reserve_) == address(0)) revert ReserveNotConfigured();
    uint256 day = HoneyProtocolDay.today();
    if (!reserve_.releasedForDay(day)) revert DayNotReleased();
    uint256 base = reserve_.maxReleaseOverDays(HoneyConstants.DAILY_CAP_RELEASE_LOOKBACK_DAYS);
    uint256 newUsed = dailyHoneyWithdrawn[day] + ordinaryAmount;
    if (newUsed > dailyCapMultiplier * base) revert DailyWithdrawCapExceeded();
    dailyHoneyWithdrawn[day] = newUsed;
  }

  function _emitHoneyWithdrawn(
    WithdrawHoneyParams calldata p,
    uint256 netAmount,
    uint256 jellyFee,
    uint256 opsFee
  ) internal {
    emit HoneyWithdrawn(
      p.withdrawalId,
      msg.sender,
      p.amount,
      netAmount,
      jellyFee,
      opsFee,
      p.usdValue,
      p.uncappedUsd,
      totalHoneyWithdrawn[msg.sender]
    );
  }

  function _verifyBeeWithdraw(
    WithdrawBeeParams calldata p,
    bytes32 typehash,
    bool idUsed
  ) internal view {
    if (p.amount == 0) revert ZeroAmount();
    if (p.usdValue == 0) revert ZeroUsdValue();
    _assertIncomeWithdrawAllowed(msg.sender);
    if (block.number > p.expiryBlock) revert SignatureExpired();
    if (idUsed) revert WithdrawalIdUsed();

    address signer = signerAddress;
    if (signer == address(0)) revert SignerNotConfigured();

    bytes32 structHash = keccak256(
      abi.encode(
        typehash,
        msg.sender,
        p.withdrawalId,
        p.amount,
        p.maxWithdrawable,
        p.usdValue,
        p.expiryBlock
      )
    );
    if (ECDSA.recover(_hashTypedDataV4(structHash), p.signature) != signer) {
      revert InvalidSignature();
    }
  }

  /// @dev After 48h without cancel, insurance is final — no further HONEY/BEE income withdraw.
  function _assertIncomeWithdrawAllowed(address user) internal view {
    IHoneyPositionRegistry registry = positionRegistry;
    if (address(registry) == address(0)) return;
    if (registry.isIncomeWithdrawLocked(user)) revert InsuranceFinalized();
  }

  /// @dev CTR-014 update; IncomePool must be registered as registry peer.
  ///      Exhausted-coverage BNB forward is best-effort (does not revert the withdraw).
  function _recordIncomeWithdrawal(address user, uint256 usdValue, uint256 uncappedUsd)
    internal
  {
    IHoneyPositionRegistry registry = positionRegistry;
    if (address(registry) == address(0)) return;
    registry.recordIncomeWithdrawal(user, usdValue, uncappedUsd);

    HoneyInsuranceVault vault = insuranceVault;
    if (address(vault) == address(0)) return;

    IHoneyPositionRegistry.Position memory pos = registry.getPosition(user);
    if (
      pos.insuredAmount != 0 && pos.insuredTotal != 0 && pos.withdrawnUsd >= pos.insuredTotal
        && !pos.insuranceClaimed
    ) {
      try vault.releaseExhaustedCoverage(user) {}
      catch {
        emit ExhaustedCoverageReleaseFailed(user);
      }
    }
  }
}
