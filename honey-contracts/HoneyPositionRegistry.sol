// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {IHoneyPositionRegistry} from "./interfaces/IHoneyPositionRegistry.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";

/// @title HoneyPositionRegistry
/// @notice CTR-014 — on-chain position, insurance, and income-withdrawal state per wallet.
/// @dev Off-chain settlement (BAT-004) owns income amounts and `pending_income` release timing.
///      Access is role-split (not a fat HoneyRegistry peer set):
///        - Contribute → `recordContribute`
///        - IncomePool → `recordIncomeWithdrawal`
///        - InsuranceVault → insurance lifecycle
///        - Position keepers (BAT-010) → sync / split-hive / forceExit
///      Cap-counted income withdraws: `positionWithdrawnUsdTowardCap ≤ 3 × addressDepositedUsd`
///      (lifetime). Round reopen after split-hive does not clear that tally.
///      A-tier role addresses freeze via `lockWiring()`; `setPositionKeeper` stays mutable.
contract HoneyPositionRegistry is Ownable, HoneyWiringLock, IHoneyPositionRegistry {
  address public contribute;
  address public incomePool;
  address public insuranceVault;
  mapping(address => bool) public positionKeepers;

  mapping(address => Position) private _positions;
  /// @dev Lifetime USD contributed — CTR-018 per-address limit and 3× withdraw-cap base.
  mapping(address => uint256) private _addressDepositedUsd;

  event ContributeUpdated(address indexed contribute);
  event IncomePoolUpdated(address indexed incomePool);
  event InsuranceVaultUpdated(address indexed insuranceVault);
  event PositionKeeperUpdated(address indexed account, bool enabled);
  event Contributed(
    address indexed user,
    uint256 indexed positionId,
    uint256 depositUsd,
    uint256 paidUsd,
    bool isFirstDeposit
  );
  event AccruedValueSynced(address indexed user, uint256 accruedValueUsd);
  event SplitHiveApplied(address indexed user, uint256 indexed positionId);
  event InsuranceRequestStarted(address indexed user, uint256 requestAt);
  event InsuranceRequestCancelled(address indexed user);
  event InsuranceRequestFinalized(address indexed user);
  event InsuranceClaimApplied(address indexed user);
  event InsuranceSurplusReleased(address indexed user, uint256 releasedAmount);
  event IncomeWithdrawalRecorded(
    address indexed user,
    uint256 usdAmount,
    uint256 uncappedUsd,
    uint256 withdrawnUsd,
    uint256 positionWithdrawnUsdTowardCap
  );
  event ForceExitApplied(address indexed user);

  error ZeroAddress();
  error Unauthorized();
  error PermanentlyBanned();
  error InsuranceRequestPending();
  error NoPendingRequest();
  error WaitingPeriodActive();
  error InvalidUncappedUsd();
  error ExceedsPositionWithdrawCap();
  error AlreadyClaimed();
  error CoverageNotExhausted();
  error PositionIdMismatch();
  error PositionNotOpen();
  error SplitHiveThresholdNotMet();

  modifier onlyContribute() {
    if (msg.sender != contribute) revert Unauthorized();
    _;
  }

  modifier onlyIncomePool() {
    if (msg.sender != incomePool) revert Unauthorized();
    _;
  }

  modifier onlyInsuranceVault() {
    if (msg.sender != insuranceVault) revert Unauthorized();
    _;
  }

  modifier onlyPositionKeeper() {
    if (!positionKeepers[msg.sender]) revert Unauthorized();
    _;
  }

  constructor(address owner_) Ownable(owner_) {}

  function lockWiring() external onlyOwner {
    _lockWiring();
  }

  function setContribute(address contribute_) external onlyOwner whenWiringUnlocked {
    if (contribute_ == address(0)) revert ZeroAddress();
    contribute = contribute_;
    emit ContributeUpdated(contribute_);
  }

  function setIncomePool(address incomePool_) external onlyOwner whenWiringUnlocked {
    if (incomePool_ == address(0)) revert ZeroAddress();
    incomePool = incomePool_;
    emit IncomePoolUpdated(incomePool_);
  }

  function setInsuranceVault(address vault_) external onlyOwner whenWiringUnlocked {
    if (vault_ == address(0)) revert ZeroAddress();
    insuranceVault = vault_;
    emit InsuranceVaultUpdated(vault_);
  }

  /// @notice Keeper allowlist — remains mutable after wiring lock (multisig / ops).
  function setPositionKeeper(address account, bool enabled) external onlyOwner {
    if (account == address(0)) revert ZeroAddress();
    positionKeepers[account] = enabled;
    emit PositionKeeperUpdated(account, enabled);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function getPosition(address user) external view override returns (Position memory) {
    return _positions[user];
  }

  /// @inheritdoc IHoneyPositionRegistry
  function permanentlyBanned(address user) external view override returns (bool) {
    return _positions[user].permanentlyBanned || _isInsuranceFinal(_positions[user]);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function isContributeLocked(address user) external view override returns (bool) {
    return _isContributeLocked(_positions[user]);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function isInsuranceFinal(address user) external view override returns (bool) {
    return _isInsuranceFinal(_positions[user]);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function isIncomeWithdrawLocked(address user) external view override returns (bool) {
    return _isInsuranceFinal(_positions[user]);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function remainingPositionWithdrawCap(address user) external view override returns (uint256) {
    uint256 cap = _addressDepositedUsd[user] * HoneyConstants.POSITION_WITHDRAW_USD_MULTIPLIER;
    uint256 used = _positions[user].positionWithdrawnUsdTowardCap;
    return used >= cap ? 0 : cap - used;
  }

  /// @notice Lifetime USD contributed (CTR-018 per-address limit + 3× withdraw-cap base).
  function addressDepositedUsd(address user) external view returns (uint256) {
    return _addressDepositedUsd[user];
  }

  /// @inheritdoc IHoneyPositionRegistry
  function recordContribute(RecordContributeParams calldata p)
    external
    override
    onlyContribute
    returns (uint256 positionId)
  {
    Position storage pos = _positions[p.user];
    if (_isContributeLocked(pos)) {
      if (pos.permanentlyBanned || _isInsuranceFinal(pos)) revert PermanentlyBanned();
      revert InsuranceRequestPending();
    }

    // Open a new round when prior round was closed (split-hive / force-exit).
    // Round-scoped counters reset; lifetime 3× withdraw tally is kept.
    if (!pos.positionOpen) {
      pos.positionId += 1;
      pos.positionOpen = true;
      pos.splitHiveApplied = false;
      pos.totalPrincipalUsd = 0;
      pos.exitBaseUsd = 0;
      pos.accruedValueUsd = 0;
      pos.hiveEnergy = 0;
    }

    pos.totalPrincipalUsd += p.depositUsd;
    pos.hiveEnergy += p.depositUsd * HoneyConstants.HIVE_ENERGY_MULTIPLIER;
    pos.exitBaseUsd = pos.totalPrincipalUsd;

    // Insurance entitlement is anchored to the first contribute only.
    if (p.isFirstDeposit) {
      pos.insuredAmount = p.insuranceBnb;
      pos.insuredValue = p.insuranceUsd;
      pos.insuredTotal = p.depositUsd;
      pos.policyEffectivity = block.timestamp;
      pos.insuranceActive = true;
      pos.insuranceClaimed = false;
    }

    _addressDepositedUsd[p.user] += p.depositUsd;

    emit Contributed(p.user, pos.positionId, p.depositUsd, p.paidUsd, p.isFirstDeposit);
    return pos.positionId;
  }

  /// @inheritdoc IHoneyPositionRegistry
  function syncAccruedValue(address user, uint256 expectedPositionId, uint256 accruedValueUsd)
    external
    override
    onlyPositionKeeper
  {
    Position storage pos = _positions[user];
    if (pos.positionId != expectedPositionId) revert PositionIdMismatch();
    pos.accruedValueUsd = accruedValueUsd;
    emit AccruedValueSynced(user, accruedValueUsd);
  }

  /// @inheritdoc IHoneyPositionRegistry
  /// @dev Requires open position, matching `positionId`, and accrued ≥ 3× exitBase (HIP-21/37).
  ///      Use `forceExit` for intentional forced closures below threshold.
  function applySplitHive(address user, uint256 expectedPositionId)
    external
    override
    onlyPositionKeeper
  {
    Position storage pos = _positions[user];
    if (!pos.positionOpen) revert PositionNotOpen();
    if (pos.positionId != expectedPositionId) revert PositionIdMismatch();
    if (pos.accruedValueUsd < pos.exitBaseUsd * HoneyConstants.HIVE_ENERGY_MULTIPLIER) {
      revert SplitHiveThresholdNotMet();
    }
    pos.hiveEnergy = 0;
    pos.positionOpen = false;
    pos.splitHiveApplied = true;
    emit SplitHiveApplied(user, pos.positionId);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function beginInsuranceRequest(address user) external override onlyInsuranceVault {
    Position storage pos = _positions[user];
    pos.insuranceRequestAt = block.timestamp;
    pos.insuranceFinalized = false;
    emit InsuranceRequestStarted(user, block.timestamp);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function cancelInsuranceRequest(address user) external override onlyInsuranceVault {
    Position storage pos = _positions[user];
    pos.insuranceRequestAt = 0;
    pos.insuranceFinalized = false;
    emit InsuranceRequestCancelled(user);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function finalizeInsuranceRequest(address user) external override onlyInsuranceVault {
    Position storage pos = _positions[user];
    if (pos.insuranceFinalized) return;
    if (pos.insuranceRequestAt == 0) revert NoPendingRequest();
    if (block.timestamp < pos.insuranceRequestAt + HoneyConstants.INSURANCE_EXECUTE_DELAY) {
      revert WaitingPeriodActive();
    }

    pos.insuranceFinalized = true;
    pos.insuranceActive = false;
    pos.permanentlyBanned = true;
    pos.hiveEnergy = 0;
    pos.positionOpen = false;
    emit InsuranceRequestFinalized(user);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function applyInsuranceClaim(address user) external override onlyInsuranceVault {
    Position storage pos = _positions[user];
    pos.insuranceActive = false;
    pos.insuranceClaimed = true;
    pos.permanentlyBanned = true;
    pos.hiveEnergy = 0;
    pos.positionOpen = false;
    emit InsuranceClaimApplied(user);
  }

  /// @inheritdoc IHoneyPositionRegistry
  function applyInsuranceSurplusRelease(address user) external override onlyInsuranceVault {
    Position storage pos = _positions[user];
    if (pos.insuranceClaimed) revert AlreadyClaimed();
    if (pos.insuredTotal == 0 || pos.withdrawnUsd < pos.insuredTotal) {
      revert CoverageNotExhausted();
    }

    uint256 released = pos.insuredAmount;
    if (released == 0) return;

    pos.insuredAmount = 0;
    pos.insuranceActive = false;
    emit InsuranceSurplusReleased(user, released);
  }

  /// @inheritdoc IHoneyPositionRegistry
  /// @dev Called by CTR-015 on each income withdraw.
  ///      Cap-counted USD (`usdAmount − uncappedUsd`) increases lifetime insurance
  ///      `withdrawnUsd` and lifetime `positionWithdrawnUsdTowardCap` (≤ 3 × deposits).
  ///      Uncapped sources (system grants, staking BEE) affect neither.
  ///      USD is the signed **credit-time** value from EIP-712 v7.
  function recordIncomeWithdrawal(address user, uint256 usdAmount, uint256 uncappedUsd)
    external
    override
    onlyIncomePool
  {
    if (usdAmount == 0) return;
    if (uncappedUsd > usdAmount) revert InvalidUncappedUsd();

    uint256 cappedUsd = usdAmount - uncappedUsd;
    if (cappedUsd == 0) {
      emit IncomeWithdrawalRecorded(
        user,
        usdAmount,
        uncappedUsd,
        _positions[user].withdrawnUsd,
        _positions[user].positionWithdrawnUsdTowardCap
      );
      return;
    }

    Position storage pos = _positions[user];
    uint256 cap = _addressDepositedUsd[user] * HoneyConstants.POSITION_WITHDRAW_USD_MULTIPLIER;
    if (pos.positionWithdrawnUsdTowardCap + cappedUsd > cap) {
      revert ExceedsPositionWithdrawCap();
    }

    pos.withdrawnUsd += cappedUsd;
    pos.positionWithdrawnUsdTowardCap += cappedUsd;
    if (pos.insuredTotal != 0 && pos.withdrawnUsd >= pos.insuredTotal) {
      pos.insuranceActive = false;
    }

    emit IncomeWithdrawalRecorded(
      user, usdAmount, uncappedUsd, pos.withdrawnUsd, pos.positionWithdrawnUsdTowardCap
    );
  }

  /// @inheritdoc IHoneyPositionRegistry
  function forceExit(address user, uint256 expectedPositionId) external override onlyPositionKeeper {
    Position storage pos = _positions[user];
    if (pos.positionId != expectedPositionId) revert PositionIdMismatch();
    pos.hiveEnergy = 0;
    pos.positionOpen = false;
    emit ForceExitApplied(user);
  }

  function _isContributeLocked(Position storage pos) internal view returns (bool) {
    return pos.permanentlyBanned || pos.insuranceRequestAt != 0;
  }

  function _isInsuranceFinal(Position storage pos) internal view returns (bool) {
    if (pos.insuranceFinalized) return true;
    if (pos.insuranceRequestAt == 0) return false;
    return block.timestamp >= pos.insuranceRequestAt + HoneyConstants.INSURANCE_EXECUTE_DELAY;
  }
}
