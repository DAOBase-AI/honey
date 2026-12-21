// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IHoneyRegistry} from "./interfaces/IHoneyRegistry.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyProtocolDay} from "./libraries/HoneyProtocolDay.sol";
import {HoneyEmergencyWithdraw} from "./HoneyEmergencyWithdraw.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";
import {IHoneyIncomePoolJelly} from "./interfaces/IHoneyIncomePoolJelly.sol";

/// @title HoneyRoyalJellyPool
/// @notice CTR-013 — custody for leadership rewards (B4–B6).
/// @dev Inflows:
///        - 5/70 of purchased BEE per contribute (via Contribute `depositBee`)
///        - 10% of HONEY withdraw fees (via IncomePool `depositHoneyFee`)
///      Daily: anyone may call `releaseDaily` to send **1% of BEE + 1% of HONEY** to
///      IncomePool (once per GMT+8 day). Emergency withdraw cannot touch BEE/HONEY.
contract HoneyRoyalJellyPool is HoneyEmergencyWithdraw, HoneyWiringLock {
  using SafeERC20 for IERC20;

  IERC20 public immutable beeToken;
  IERC20 public immutable honeyToken;
  IHoneyRegistry public registry;

  /// @notice CTR-015 — receives daily 1% BEE+HONEY release; returns unused after settle.
  address public incomePool;

  uint256 public totalBeeReleased;
  uint256 public totalHoneyReleased;

  mapping(uint256 => uint256) public releasedBeeByDay;
  mapping(uint256 => uint256) public releasedHoneyByDay;
  mapping(uint256 => bool) public releasedForDay;
  mapping(uint256 => bool) public sweptForDay;

  event RegistryUpdated(address indexed registry);
  event IncomePoolUpdated(address indexed previousPool, address indexed newPool);
  event BeeReceived(address indexed from, uint256 amount);
  event HoneyFeeReceived(address indexed from, uint256 amount);
  event JellyReleased(
    uint256 indexed day,
    uint256 beeAmount,
    uint256 honeyAmount,
    uint256 beeBalanceBefore,
    uint256 honeyBalanceBefore
  );
  event JellyUnusedSwept(uint256 indexed day, uint256 unusedBee, uint256 unusedHoney);

  error Unauthorized();
  error IncomePoolNotConfigured();
  error ZeroRelease();
  error DayNotReleased();
  error AlreadySwept();
  error ExcessExceedsReleased();
  error ProtectedToken();

  modifier onlyPeer() {
    if (!registry.isPeer(msg.sender)) revert Unauthorized();
    _;
  }

  constructor(address beeToken_, address honeyToken_, address registry_, address owner_)
    HoneyEmergencyWithdraw(owner_)
  {
    if (beeToken_ == address(0) || honeyToken_ == address(0) || registry_ == address(0)) {
      revert ZeroAddress();
    }
    beeToken = IERC20(beeToken_);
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

  function setIncomePool(address incomePool_) external onlyOwner whenWiringUnlocked {
    if (incomePool_ == address(0)) revert ZeroAddress();
    address previous = incomePool;
    incomePool = incomePool_;
    emit IncomePoolUpdated(previous, incomePool_);
  }

  /// @notice Receive BEE from Contribute (5% path).
  function depositBee(uint256 amount) external onlyPeer {
    if (amount == 0) revert ZeroAmount();
    beeToken.safeTransferFrom(msg.sender, address(this), amount);
    emit BeeReceived(msg.sender, amount);
  }

  /// @notice Receive HONEY withdraw fee (10% of fee) from IncomePool — recorded for custody.
  function depositHoneyFee(uint256 amount) external onlyPeer {
    if (amount == 0) revert ZeroAmount();
    honeyToken.safeTransferFrom(msg.sender, address(this), amount);
    emit HoneyFeeReceived(msg.sender, amount);
  }

  /// @notice Preview today's 1% BEE + 1% HONEY release without transferring.
  function previewRelease()
    external
    view
    returns (uint256 beeAmount, uint256 honeyAmount, uint256 beeBalance, uint256 honeyBalance)
  {
    beeBalance = beeToken.balanceOf(address(this));
    honeyBalance = honeyToken.balanceOf(address(this));
    beeAmount = (beeBalance * HoneyConstants.ROYAL_JELLY_DAILY_RATE_BPS) / HoneyConstants.BPS;
    honeyAmount = (honeyBalance * HoneyConstants.ROYAL_JELLY_DAILY_RATE_BPS) / HoneyConstants.BPS;
  }

  /// @notice Release 1% of BEE and 1% of HONEY to IncomePool. Permissionless; once per GMT+8 day.
  /// @dev Idempotent: re-call the same GMT+8 day returns the prior amounts without transferring again.
  function releaseDaily() external nonReentrant returns (uint256 beeAmount, uint256 honeyAmount) {
    uint256 protocolDay = HoneyProtocolDay.today();
    if (releasedForDay[protocolDay]) {
      return (releasedBeeByDay[protocolDay], releasedHoneyByDay[protocolDay]);
    }

    address pool = incomePool;
    if (pool == address(0)) revert IncomePoolNotConfigured();

    uint256 beeBefore = beeToken.balanceOf(address(this));
    uint256 honeyBefore = honeyToken.balanceOf(address(this));
    beeAmount = (beeBefore * HoneyConstants.ROYAL_JELLY_DAILY_RATE_BPS) / HoneyConstants.BPS;
    honeyAmount = (honeyBefore * HoneyConstants.ROYAL_JELLY_DAILY_RATE_BPS) / HoneyConstants.BPS;
    if (beeAmount == 0 && honeyAmount == 0) revert ZeroRelease();

    releasedForDay[protocolDay] = true;
    releasedBeeByDay[protocolDay] = beeAmount;
    releasedHoneyByDay[protocolDay] = honeyAmount;
    totalBeeReleased += beeAmount;
    totalHoneyReleased += honeyAmount;

    if (beeAmount > 0) beeToken.forceApprove(pool, beeAmount);
    if (honeyAmount > 0) honeyToken.forceApprove(pool, honeyAmount);
    IHoneyIncomePoolJelly(pool).receiveJellyRelease(beeAmount, honeyAmount);

    emit JellyReleased(protocolDay, beeAmount, honeyAmount, beeBefore, honeyBefore);
  }

  /// @notice After BAT-004, return undistributed BEE/HONEY from IncomePool to this pool.
  /// @dev Peer/keeper only. Once per GMT+8 day. Amounts must be ≤ today's release.
  function sweepUnused(uint256 unusedBee, uint256 unusedHoney)
    external
    onlyPeer
    nonReentrant
  {
    uint256 protocolDay = HoneyProtocolDay.today();
    if (!releasedForDay[protocolDay]) revert DayNotReleased();
    if (sweptForDay[protocolDay]) revert AlreadySwept();
    if (unusedBee > releasedBeeByDay[protocolDay] || unusedHoney > releasedHoneyByDay[protocolDay]) {
      revert ExcessExceedsReleased();
    }

    address pool = incomePool;
    if (pool == address(0)) revert IncomePoolNotConfigured();

    sweptForDay[protocolDay] = true;
    if (unusedBee > 0 || unusedHoney > 0) {
      IHoneyIncomePoolJelly(pool).returnJellyRemainder(unusedBee, unusedHoney);
    }
    emit JellyUnusedSwept(protocolDay, unusedBee, unusedHoney);
  }

  function poolBalances() external view returns (uint256 beeBalance, uint256 honeyBalance) {
    beeBalance = beeToken.balanceOf(address(this));
    honeyBalance = honeyToken.balanceOf(address(this));
  }

  /// @notice Recover mis-sent ERC20 — cannot withdraw BEE or HONEY.
  function emergencyWithdraw(address token, address recipient, uint256 amount)
    external
    override
    onlyOwner
    nonReentrant
  {
    if (token == address(beeToken) || token == address(honeyToken)) revert ProtectedToken();
    _emergencyWithdrawToken(token, recipient, amount);
  }

  /// @notice Native BNB emergency withdraw disabled.
  function emergencyWithdrawBnb(address, uint256) external pure override {
    revert ProtectedToken();
  }
}
