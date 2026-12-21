// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {IHoneyPositionRegistry} from "./interfaces/IHoneyPositionRegistry.sol";
import {HoneyStakingPool} from "./HoneyStakingPool.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";

/// @title HoneyInsuranceVault
/// @notice CTR-008 — 30% BNB vault + insurance request / 48h finalize / BNB payout.
/// @dev Inflow: CTR-004 `deposit()` on the member's **first** contribute only. Follow-on
///      insurance BNB uses `depositSurplus()` → `pendingSurplus`. Exhausted / partial-claim
///      excess also accrue to `pendingSurplus` and are pushed via permissionless `flushSurplus`
///      (a rejecting Safe must not DoS user claims or contribute).
///      No operator drain, no LP add, no owner emergency withdraw.
///      A-tier wiring freezes via `lockWiring()`.
contract HoneyInsuranceVault is Ownable, ReentrancyGuard, HoneyWiringLock {
  IHoneyPositionRegistry public positionRegistry;
  HoneyStakingPool public stakingPool;
  mapping(address => bool) public authorizedFunders; // HoneyContribute
  uint256 public totalReceived;
  /// @notice Sum of outstanding first-deposit `insuredAmount` reservations.
  uint256 public totalReservedInsured;
  /// @notice Destination for follow-on / exhausted / partial-claim excess BNB (2nd vault).
  address public surplusReceiver;
  /// @notice Accrued surplus BNB waiting for `flushSurplus` (does not block user claims).
  uint256 public pendingSurplus;

  event PositionRegistryUpdated(address indexed positionRegistry);
  event StakingPoolUpdated(address indexed stakingPool);
  event FunderUpdated(address indexed funder, bool enabled);
  event SurplusReceiverUpdated(address indexed previousReceiver, address indexed newReceiver);
  event BnbReceived(address indexed from, uint256 amount);
  event InsuranceRequested(address indexed user, uint256 requestAt);
  event InsuranceRequestCancelled(address indexed user);
  event InsuranceRequestFinalized(address indexed user);
  event InsuranceClaimed(address indexed user, uint256 payoutBnb, uint256 remainingUsd);
  event ExhaustedCoverageReleased(address indexed user, address indexed to, uint256 amount);
  event SurplusAccrued(address indexed reason, uint256 amount, uint256 pendingSurplus);
  event SurplusFlushed(address indexed to, uint256 amount);

  error ZeroAddress();
  error ZeroAmount();
  error TransferFailed();
  error Unauthorized();
  error NotEligible();
  error AlreadyPaidBack();
  error AlreadyClaimed();
  error PermanentlyBanned();
  error InsufficientBalance();
  error ExceedsInsuranceEntitlement();
  error RequestAlreadyPending();
  error NoPendingRequest();
  error CannotCancel();
  error WaitingPeriodActive();
  error SurplusReceiverNotConfigured();
  error CoverageNotExhausted();

  modifier onlyFunder() {
    if (!authorizedFunders[msg.sender]) revert Unauthorized();
    _;
  }

  constructor(address positionRegistry_, address owner_) Ownable(owner_) {
    if (positionRegistry_ == address(0)) revert ZeroAddress();
    positionRegistry = IHoneyPositionRegistry(positionRegistry_);
  }

  function lockWiring() external onlyOwner {
    _lockWiring();
  }

  receive() external payable {
    totalReceived += msg.value;
    emit BnbReceived(msg.sender, msg.value);
  }

  function setPositionRegistry(address registry_) external onlyOwner whenWiringUnlocked {
    if (registry_ == address(0)) revert ZeroAddress();
    positionRegistry = IHoneyPositionRegistry(registry_);
    emit PositionRegistryUpdated(registry_);
  }

  function setStakingPool(address stakingPool_) external onlyOwner whenWiringUnlocked {
    stakingPool = HoneyStakingPool(stakingPool_);
    emit StakingPoolUpdated(stakingPool_);
  }

  function setAuthorizedFunder(address funder, bool enabled) external onlyOwner whenWiringUnlocked {
    authorizedFunders[funder] = enabled;
    emit FunderUpdated(funder, enabled);
  }

  /// @notice Configure where follow-on / exhausted insurance BNB is forwarded (2nd vault Safe).
  function setSurplusReceiver(address receiver) external onlyOwner whenWiringUnlocked {
    if (receiver == address(0) || receiver == address(this)) revert ZeroAddress();
    address previous = surplusReceiver;
    surplusReceiver = receiver;
    emit SurplusReceiverUpdated(previous, receiver);
  }

  /// @notice Contribute forwards 30% BNB of a member's **first** deposit here.
  function deposit() external payable onlyFunder {
    if (msg.value == 0) revert ZeroAmount();
    // `balance` already includes msg.value; reservations + pending surplus must remain covered.
    if (address(this).balance < totalReservedInsured + pendingSurplus + msg.value) {
      revert InsufficientBalance();
    }
    totalReservedInsured += msg.value;
    totalReceived += msg.value;
    emit BnbReceived(msg.sender, msg.value);
  }

  /// @notice Contribute forwards follow-on insurance BNB here (not claimable; queued for 2nd vault).
  /// @dev Accrues to `pendingSurplus` so a rejecting Safe cannot DoS contribute.
  function depositSurplus() external payable onlyFunder {
    if (msg.value == 0) revert ZeroAmount();
    totalReceived += msg.value;
    pendingSurplus += msg.value;
    emit BnbReceived(msg.sender, msg.value);
    emit SurplusAccrued(msg.sender, msg.value, pendingSurplus);
  }

  /// @notice Accrue a member's reserved first-deposit insurance BNB once coverage is exhausted.
  /// @dev Permissionless / keeper-callable. Also invoked by CTR-015 after income withdraw.
  ///      Requires `withdrawnUsd >= insuredTotal`, unclaimed reservation. BNB is queued in
  ///      `pendingSurplus` and pushed via `flushSurplus` so a rejecting Safe cannot DoS payouts.
  function releaseExhaustedCoverage(address user) external nonReentrant {
    IHoneyPositionRegistry.Position memory pos = positionRegistry.getPosition(user);
    if (pos.insuredAmount == 0) revert ZeroAmount();
    if (pos.insuranceClaimed) revert AlreadyClaimed();
    if (pos.insuredTotal == 0 || pos.withdrawnUsd < pos.insuredTotal) {
      revert CoverageNotExhausted();
    }

    uint256 amount = pos.insuredAmount;
    if (address(this).balance < totalReservedInsured + pendingSurplus) {
      revert InsufficientBalance();
    }

    positionRegistry.applyInsuranceSurplusRelease(user);
    totalReservedInsured -= amount;
    pendingSurplus += amount;

    emit SurplusAccrued(user, amount, pendingSurplus);
    emit ExhaustedCoverageReleased(user, surplusReceiver, amount);
  }

  /// @notice Push accrued surplus BNB to `surplusReceiver`. Permissionless.
  function flushSurplus() external nonReentrant {
    uint256 amount = pendingSurplus;
    if (amount == 0) revert ZeroAmount();
    address receiver = surplusReceiver;
    if (receiver == address(0)) revert SurplusReceiverNotConfigured();
    if (address(this).balance < amount) revert InsufficientBalance();

    pendingSurplus = 0;
    (bool ok,) = receiver.call{value: amount}("");
    if (!ok) {
      pendingSurplus = amount;
      revert TransferFailed();
    }
    emit SurplusFlushed(receiver, amount);
  }

  /// @notice Start the 48-hour cancel window. Contribute and stake lock immediately.
  function requestInsurance() external {
    IHoneyPositionRegistry.Position memory pos = positionRegistry.getPosition(msg.sender);
    _requireInsuranceEligible(pos);
    if (pos.insuranceRequestAt != 0) revert RequestAlreadyPending();

    positionRegistry.beginInsuranceRequest(msg.sender);
    emit InsuranceRequested(msg.sender, block.timestamp);
  }

  /// @notice Cancel a pending request before the 48-hour window elapses.
  function cancelInsuranceRequest() external {
    IHoneyPositionRegistry.Position memory pos = positionRegistry.getPosition(msg.sender);
    if (pos.insuranceRequestAt == 0) revert NoPendingRequest();
    if (pos.insuranceFinalized) revert CannotCancel();
    if (block.timestamp >= pos.insuranceRequestAt + HoneyConstants.INSURANCE_EXECUTE_DELAY) {
      revert CannotCancel();
    }

    positionRegistry.cancelInsuranceRequest(msg.sender);
    emit InsuranceRequestCancelled(msg.sender);
  }

  /// @notice Persist automatic finalization after 48h. Permissionless (keeper / BAT-010 / user).
  function finalizeInsurance(address user) public {
    IHoneyPositionRegistry.Position memory pos = positionRegistry.getPosition(user);
    if (pos.insuranceRequestAt == 0) revert NoPendingRequest();
    if (block.timestamp < pos.insuranceRequestAt + HoneyConstants.INSURANCE_EXECUTE_DELAY) {
      revert WaitingPeriodActive();
    }
    if (pos.insuranceFinalized) return;

    positionRegistry.finalizeInsuranceRequest(user);
    if (address(stakingPool) != address(0)) {
      stakingPool.deactivateUserLots(user);
    }
    emit InsuranceRequestFinalized(user);
  }

  /// @notice Quote BNB payout from remaining coverage (no eligibility checks).
  function previewPayout(address user)
    external
    view
    returns (uint256 payoutBnb, uint256 remainingUsd)
  {
    return _computePayout(positionRegistry.getPosition(user));
  }

  /// @notice Withdraw remaining insurance BNB after the 48h window. Finalizes first if needed.
  /// @dev Pays `_computePayout` to the user. Unused reservation (`insuredAmount − payout`)
  ///      accrues to `pendingSurplus` (flushed separately) so a rejecting surplus Safe cannot
  ///      revert the member's claim.
  function claimInsurance() external nonReentrant {
    IHoneyPositionRegistry.Position memory pos = positionRegistry.getPosition(msg.sender);

    if (pos.insuranceClaimed) revert AlreadyClaimed();
    if (pos.insuranceRequestAt == 0) revert NoPendingRequest();
    if (block.timestamp < pos.insuranceRequestAt + HoneyConstants.INSURANCE_EXECUTE_DELAY) {
      revert WaitingPeriodActive();
    }

    finalizeInsurance(msg.sender);
    pos = positionRegistry.getPosition(msg.sender);

    (uint256 payoutBnb, uint256 remainingUsd) = _computePayout(pos);
    uint256 reserved = pos.insuredAmount;
    // HIP-28: zero rounded BNB still settles when a reservation remains (full amount → surplus).
    if (reserved == 0) revert ZeroAmount();
    if (payoutBnb > reserved) revert ExceedsInsuranceEntitlement();

    uint256 excess = reserved - payoutBnb;
    if (address(this).balance < totalReservedInsured + pendingSurplus) {
      revert InsufficientBalance();
    }

    positionRegistry.applyInsuranceClaim(msg.sender);
    totalReservedInsured -= reserved;

    if (excess > 0) {
      pendingSurplus += excess;
      emit SurplusAccrued(msg.sender, excess, pendingSurplus);
      emit ExhaustedCoverageReleased(msg.sender, surplusReceiver, excess);
    }

    if (payoutBnb > 0) {
      (bool ok,) = msg.sender.call{value: payoutBnb}("");
      if (!ok) revert TransferFailed();
    }

    emit InsuranceClaimed(msg.sender, payoutBnb, remainingUsd);
  }

  function vaultBalance() external view returns (uint256) {
    return address(this).balance;
  }

  function _requireInsuranceEligible(IHoneyPositionRegistry.Position memory pos) internal view {
    if (pos.permanentlyBanned || pos.insuranceFinalized) revert PermanentlyBanned();
    if (pos.insuranceClaimed) revert AlreadyClaimed();
    if (pos.policyEffectivity == 0) revert NotEligible();
    if (block.timestamp < pos.policyEffectivity + HoneyConstants.INSURANCE_PERIOD) {
      revert NotEligible();
    }
    if (pos.withdrawnUsd >= pos.insuredTotal) revert AlreadyPaidBack();
    if (!pos.insuranceActive) revert NotEligible();
  }

  /// @dev `payoutBnb = insuredAmount * min(1, (insuredTotal - withdrawnUsd) / insuredValue)`.
  function _computePayout(IHoneyPositionRegistry.Position memory pos)
    internal
    pure
    returns (uint256 payoutBnb, uint256 remainingUsd)
  {
    if (pos.insuredAmount == 0 || pos.insuredValue == 0 || pos.insuredTotal == 0) {
      return (0, 0);
    }
    if (pos.withdrawnUsd >= pos.insuredTotal) {
      return (0, 0);
    }

    remainingUsd = pos.insuredTotal - pos.withdrawnUsd;
    if (remainingUsd >= pos.insuredValue) {
      payoutBnb = pos.insuredAmount;
    } else {
      payoutBnb = (pos.insuredAmount * remainingUsd) / pos.insuredValue;
    }
  }
}
