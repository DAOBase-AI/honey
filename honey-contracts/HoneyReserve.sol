// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyProtocolDay} from "./libraries/HoneyProtocolDay.sol";
import {IPancakePair} from "./interfaces/IPancakePair.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";

/// @title HoneyReserve
/// @notice CTR-006 — genesis HONEY custody; daily release
///         `R = min(lpHoney × 2%, reserveBalance × 3%)`.
/// @dev Anyone may call `releaseDaily` once per GMT+8 day (deterministic amount).
///      A zero computed release still marks the day released (HIP-40) so IncomePool's
///      day-gate can clear without inventing a positive allowance.
///      No emergency withdraw — mis-sent tokens are unrecoverable after wiring lock.
///      A-tier wiring (`escrow`, `honeyBeePair`) freezes via `lockWiring()`.
contract HoneyReserve is Ownable, ReentrancyGuard, HoneyWiringLock {
  using SafeERC20 for IERC20;

  IERC20 public immutable honeyToken;

  address public escrow; // CTR-007 receives daily R
  address public honeyBeePair; // Pancake V2 HONEY/BEE pair
  uint256 public totalReleased; // cumulative HONEY released (analytics)
  /// @notice Most recent daily release amount (may be zero on a zero-release day).
  uint256 public lastReleaseAmount;
  mapping(uint256 => bool) public releasedForDay;
  /// @notice HONEY released for each GMT+8 protocol day (0 if that day released zero).
  mapping(uint256 => uint256) public releaseAmountForDay;

  event EscrowUpdated(address indexed previousEscrow, address indexed newEscrow);
  event HoneyBeePairUpdated(address indexed previousPair, address indexed newPair);
  event ReserveReleased(
    uint256 indexed day,
    uint256 amount,
    uint256 lpHoney,
    uint256 reserveBalance
  );

  error EscrowNotConfigured();
  error PairNotConfigured();
  error InvalidPair();
  error AlreadyReleased();
  error ZeroAddress();
  error InvalidLookback();

  constructor(address honeyToken_, address owner_) Ownable(owner_) {
    if (honeyToken_ == address(0)) revert ZeroAddress();
    honeyToken = IERC20(honeyToken_);
  }

  function lockWiring() external onlyOwner {
    _lockWiring();
  }

  function setEscrow(address escrow_) external onlyOwner whenWiringUnlocked {
    if (escrow_ == address(0)) revert ZeroAddress();
    address previous = escrow;
    escrow = escrow_;
    emit EscrowUpdated(previous, escrow_);
  }

  /// @notice Wire the official HONEY/BEE pair used for the LP term of R.
  function setHoneyBeePair(address pair_) external onlyOwner whenWiringUnlocked {
    if (pair_ == address(0)) revert ZeroAddress();
    IPancakePair pair = IPancakePair(pair_);
    address t0 = pair.token0();
    address t1 = pair.token1();
    address honey = address(honeyToken);
    if (t0 != honey && t1 != honey) revert InvalidPair();
    address previous = honeyBeePair;
    honeyBeePair = pair_;
    emit HoneyBeePairUpdated(previous, pair_);
  }

  /// @notice Preview today's release without transferring.
  function previewRelease()
    external
    view
    returns (uint256 amount, uint256 lpHoney, uint256 balance)
  {
    return _computeRelease();
  }

  /// @notice Max `releaseAmountForDay` over the last `lookbackDays` GMT+8 midnights (HIP-40).
  /// @dev Protocol day keys are unix timestamps of 00:00 GMT+8, so lookback steps by `1 days`.
  ///      Used by IncomePool as the daily ordinary-withdraw cap base.
  function maxReleaseOverDays(uint256 lookbackDays) external view returns (uint256 maxAmount) {
    if (lookbackDays == 0) revert InvalidLookback();
    uint256 day = HoneyProtocolDay.today();
    maxAmount = releaseAmountForDay[day];
    for (uint256 i = 1; i < lookbackDays; ) {
      uint256 offset = i * 1 days;
      if (day >= offset) {
        uint256 a = releaseAmountForDay[day - offset];
        if (a > maxAmount) maxAmount = a;
      }
      unchecked {
        ++i;
      }
    }
  }

  /// @notice Release daily R to escrow. Permissionless; once per GMT+8 day.
  /// @dev Zero computed R still marks the day released and records amount 0 (HIP-40).
  /// @return amount HONEY transferred this call (0 when R is zero).
  function releaseDaily() external nonReentrant returns (uint256 amount) {
    uint256 protocolDay = HoneyProtocolDay.today();
    if (releasedForDay[protocolDay]) revert AlreadyReleased();

    address escrow_ = escrow;
    if (escrow_ == address(0)) revert EscrowNotConfigured();

    uint256 lpHoney;
    uint256 balance;
    (amount, lpHoney, balance) = _computeRelease();

    releasedForDay[protocolDay] = true;
    releaseAmountForDay[protocolDay] = amount;
    lastReleaseAmount = amount;
    if (amount > 0) {
      totalReleased += amount;
      honeyToken.safeTransfer(escrow_, amount);
      balance -= amount;
    }

    emit ReserveReleased(protocolDay, amount, lpHoney, balance);
  }

  function reserveBalance() external view returns (uint256) {
    return honeyToken.balanceOf(address(this));
  }

  /// @dev R = min(lpHoney × 2%, reserveBalance × 3%).
  function _computeRelease()
    internal
    view
    returns (uint256 amount, uint256 lpHoney, uint256 balance)
  {
    address pair_ = honeyBeePair;
    if (pair_ == address(0)) revert PairNotConfigured();

    lpHoney = _lpHoneyReserve(pair_);
    balance = honeyToken.balanceOf(address(this));

    uint256 fromLp = (lpHoney * HoneyConstants.RESERVE_LP_RELEASE_BPS) / HoneyConstants.BPS;
    uint256 fromReserve = (balance * HoneyConstants.RESERVE_BALANCE_RELEASE_BPS) / HoneyConstants.BPS;
    amount = fromLp < fromReserve ? fromLp : fromReserve;
  }

  function _lpHoneyReserve(address pair_) internal view returns (uint256) {
    IPancakePair pair = IPancakePair(pair_);
    (uint112 r0, uint112 r1,) = pair.getReserves();
    if (pair.token0() == address(honeyToken)) {
      return uint256(r0);
    }
    return uint256(r1);
  }
}
