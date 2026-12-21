// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {IHoneyRegistry} from "./interfaces/IHoneyRegistry.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyProtocolDay} from "./libraries/HoneyProtocolDay.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";

/// @title HoneyEscrow
/// @notice CTR-007 — daily distributable HONEY buffer between Reserve and IncomePool.
/// @dev Flow: Reserve releases R → Escrow → IncomePool (user withdraws) →
///      end-of-day sweep returns unused HONEY to Reserve (and optionally Royal Jelly).
///
///      **Funding口径 (HIP-36):** `fundIncomePool(amount)` must transfer only the day's
///      **already-booked / credited** member HONEY (BAT-021 / keeper accounting), not the
///      entire daily Reserve release. Credited inventory that members have not withdrawn
///      remains in IncomePool as carry-forward inventory (not an IOU). Unspent Escrow
///      remainder returns via `sweepToReserve`.
///
///      **Jelly split hook (HIP-36):** `jellySweepBps` of the Escrow remainder may be routed to
///      `jellySweepRecipient` (Royal Jelly pool). Default `0` = 100% to Reserve. Configuration is
///      **pre-`lockWiring` only** (B-tier: Escrow ownership is renounced after lock, so the split
///      is immutable thereafter). This package ships with `bps = 0` (hook reserved, not enabled);
///      complementary audit may introduce a post-lock adjustable schedule (e.g. Timelock peer +
///      end-date) if product requires a time-bounded jelly share.
///
///      No emergency withdraw. A-tier wiring freezes via `lockWiring()`.
contract HoneyEscrow is Ownable, ReentrancyGuard, HoneyWiringLock {
  using SafeERC20 for IERC20;

  IERC20 public immutable honeyToken;
  IHoneyRegistry public registry;

  address public reserve; // CTR-006
  address public incomePool; // CTR-015
  /// @notice Optional Royal Jelly (or other) recipient for the jelly share of end-of-day sweep.
  address public jellySweepRecipient;
  /// @notice BPS of Escrow remainder sent to `jellySweepRecipient` on sweep (0 = all to Reserve).
  uint256 public jellySweepBps;
  mapping(uint256 => bool) public sweptForDay;

  event RegistryUpdated(address indexed registry);
  event ReserveUpdated(address indexed previousReserve, address indexed newReserve);
  event IncomePoolUpdated(address indexed previousPool, address indexed newPool);
  event JellySweepConfigUpdated(address indexed recipient, uint256 bps);
  event FundedIncomePool(uint256 amount);
  event SweptToReserve(uint256 indexed day, uint256 toReserve, uint256 toJelly);

  error Unauthorized();
  error AlreadySwept();
  error ZeroAddress();
  error ZeroAmount();
  error DayMismatch();
  error InvalidBps();
  error JellyRecipientNotConfigured();

  modifier onlyKeeper() {
    if (!registry.isPeer(msg.sender)) revert Unauthorized();
    _;
  }

  constructor(address honeyToken_, address registry_, address owner_) Ownable(owner_) {
    if (honeyToken_ == address(0) || registry_ == address(0)) revert ZeroAddress();
    honeyToken = IERC20(honeyToken_);
    registry = IHoneyRegistry(registry_);
  }

  function lockWiring() external onlyOwner {
    _lockWiring();
  }

  function setRegistry(address registry_) external onlyOwner whenWiringUnlocked {
    if (registry_ == address(0)) revert ZeroAddress();
    registry = IHoneyRegistry(registry_);
    emit RegistryUpdated(registry_);
  }

  function setReserve(address reserve_) external onlyOwner whenWiringUnlocked {
    if (reserve_ == address(0)) revert ZeroAddress();
    address previous = reserve;
    reserve = reserve_;
    emit ReserveUpdated(previous, reserve_);
  }

  function setIncomePool(address incomePool_) external onlyOwner whenWiringUnlocked {
    if (incomePool_ == address(0)) revert ZeroAddress();
    address previous = incomePool;
    incomePool = incomePool_;
    emit IncomePoolUpdated(previous, incomePool_);
  }

  /// @notice Configure Escrow→Jelly remainder split (HIP-36). `bps=0` disables the jelly leg.
  /// @dev Pre-`lockWiring` only. After lock + renounce this config cannot change in this package.
  function setJellySweepConfig(address recipient, uint256 bps) external onlyOwner whenWiringUnlocked {
    if (bps > HoneyConstants.BPS) revert InvalidBps();
    if (bps > 0 && recipient == address(0)) revert ZeroAddress();
    jellySweepRecipient = recipient;
    jellySweepBps = bps;
    emit JellySweepConfigUpdated(recipient, bps);
  }

  /// @notice Keeper moves HONEY from escrow to IncomePool to cover signed withdrawals.
  /// @dev `amount` should equal the day's already-booked member HONEY total (HIP-36),
  ///      not the full Reserve release for the day.
  function fundIncomePool(uint256 amount) external onlyKeeper nonReentrant {
    if (amount == 0) revert ZeroAmount();
    address pool = incomePool;
    if (pool == address(0)) revert ZeroAddress();
    honeyToken.safeTransfer(pool, amount);
    emit FundedIncomePool(amount);
  }

  /// @notice Return unspent daily release to Reserve (and optional jelly share). Keeper only;
  ///         once per GMT+8 day.
  /// @param expectedDay Keeper-supplied GMT+8 day key; must equal `HoneyProtocolDay.today()`
  ///        so a delayed tx cannot sweep the following day's `releaseDaily` funding (HIP-20).
  /// @dev Must stay `onlyKeeper`: a permissionless sweep in the same tx as `releaseDaily`
  ///      can starve IncomePool funding and DoS all withdrawals for the day.
  function sweepToReserve(uint256 expectedDay) external onlyKeeper nonReentrant {
    uint256 protocolDay = HoneyProtocolDay.today();
    if (expectedDay != protocolDay) revert DayMismatch();
    if (sweptForDay[protocolDay]) revert AlreadySwept();
    address reserve_ = reserve;
    if (reserve_ == address(0)) revert ZeroAddress();

    uint256 balance = honeyToken.balanceOf(address(this));
    if (balance == 0) revert ZeroAmount();

    uint256 bps = jellySweepBps;
    uint256 toJelly = (balance * bps) / HoneyConstants.BPS;
    uint256 toReserve = balance - toJelly;
    if (toJelly > 0) {
      address jelly_ = jellySweepRecipient;
      if (jelly_ == address(0)) revert JellyRecipientNotConfigured();
      honeyToken.safeTransfer(jelly_, toJelly);
    }

    sweptForDay[protocolDay] = true;
    if (toReserve > 0) {
      honeyToken.safeTransfer(reserve_, toReserve);
    }
    emit SweptToReserve(protocolDay, toReserve, toJelly);
  }

  function escrowBalance() external view returns (uint256) {
    return honeyToken.balanceOf(address(this));
  }
}
