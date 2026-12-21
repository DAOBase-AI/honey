// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {HoneyOperable} from "./HoneyOperable.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyProtocolDay} from "./libraries/HoneyProtocolDay.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";

/// @title HoneyConfig
/// @notice CTR-018 — on-chain mirror of ADM-012 early deposit limits.
/// @dev Limits can be disabled at launch (`limitsEnabled = false`) with max uint caps.
///      Protocol day and per-address daily counters use GMT+8 midnights and auto-sync
///      on deposit recording — no separate keeper `advanceProtocolDay` required.
///      `recordDailyDeposit` is Contribute-only and atomically checks + records.
///      `contribute` wiring freezes via `lockWiring()` (aligned with PositionRegistry).
contract HoneyConfig is HoneyOperable, HoneyWiringLock {
  address public contribute;

  uint256 public minContributeUsd = HoneyConstants.MIN_CONTRIBUTE_USD;
  uint256 public perAddressLimitUsd = type(uint256).max;
  uint256 public dailyProtocolLimitUsd = type(uint256).max;
  bool public limitsEnabled;

  uint256 public currentProtocolDay;
  uint256 public dailyProtocolDepositedUsd; // reset when protocol day advances
  mapping(uint256 => mapping(address => uint256)) public dailyAddressDepositedUsd;

  event ContributeUpdated(address indexed contribute);
  event MinContributeUsdUpdated(uint256 previousValue, uint256 newValue);
  event PerAddressLimitUpdated(uint256 previousValue, uint256 newValue);
  event DailyProtocolLimitUpdated(uint256 previousValue, uint256 newValue);
  event LimitsEnabledUpdated(bool enabled);
  event ProtocolDayAdvanced(uint256 previousDay, uint256 newDay);
  event DailyDepositRecorded(address indexed user, uint256 depositUsd, uint256 protocolDay);

  error ZeroAddress();
  error Unauthorized();
  error LimitExceeded();

  modifier onlyContribute() {
    if (msg.sender != contribute) revert Unauthorized();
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

  function setMinContributeUsd(uint256 value) external onlyOwnerOrOperator {
    uint256 previous = minContributeUsd;
    minContributeUsd = value;
    emit MinContributeUsdUpdated(previous, value);
  }

  function setPerAddressLimitUsd(uint256 value) external onlyOwnerOrOperator {
    uint256 previous = perAddressLimitUsd;
    perAddressLimitUsd = value;
    emit PerAddressLimitUpdated(previous, value);
  }

  function setDailyProtocolLimitUsd(uint256 value) external onlyOwnerOrOperator {
    uint256 previous = dailyProtocolLimitUsd;
    dailyProtocolLimitUsd = value;
    emit DailyProtocolLimitUpdated(previous, value);
  }

  function setLimitsEnabled(bool enabled) external onlyOwnerOrOperator {
    limitsEnabled = enabled;
    emit LimitsEnabledUpdated(enabled);
  }

  /// @notice Sync to today's 00:00 GMT+8 and reset the daily protocol deposit counter.
  /// @dev Permissionless. Also invoked automatically by `recordDailyDeposit`.
  function advanceProtocolDay() external {
    _syncDay();
  }

  /// @notice Atomically record a deposit against daily caps (Contribute-only).
  /// @dev Syncs GMT+8 day, applies `depositUsd` to both counters, then reverts if either
  ///      cap is exceeded. Check-after-add in one call so sequential txs cannot both pass
  ///      a stale pre-check from a separate view.
  function recordDailyDeposit(address user, uint256 depositUsd) external onlyContribute {
    _syncDay();
    uint256 newAddressTotal = dailyAddressDepositedUsd[currentProtocolDay][user] + depositUsd;
    uint256 newProtocolTotal = dailyProtocolDepositedUsd + depositUsd;
    if (newAddressTotal > perAddressLimitUsd || newProtocolTotal > dailyProtocolLimitUsd) {
      revert LimitExceeded();
    }
    dailyAddressDepositedUsd[currentProtocolDay][user] = newAddressTotal;
    dailyProtocolDepositedUsd = newProtocolTotal;
    emit DailyDepositRecorded(user, depositUsd, currentProtocolDay);
  }

  /// @notice Today's per-address deposited USD (assumes day already synced).
  function addressDepositedToday(address user) external view returns (uint256) {
    return dailyAddressDepositedUsd[currentProtocolDay][user];
  }

  function _syncDay() internal {
    uint256 newDay = HoneyProtocolDay.today();
    if (newDay <= currentProtocolDay) return;
    uint256 previous = currentProtocolDay;
    currentProtocolDay = newDay;
    dailyProtocolDepositedUsd = 0;
    emit ProtocolDayAdvanced(previous, newDay);
  }
}
