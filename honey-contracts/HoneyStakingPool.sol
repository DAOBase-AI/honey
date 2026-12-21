// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IHoneyRegistry} from "./interfaces/IHoneyRegistry.sol";
import {IHoneyPositionRegistry} from "./interfaces/IHoneyPositionRegistry.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyProtocolDay} from "./libraries/HoneyProtocolDay.sol";
import {HoneyEmergencyWithdraw} from "./HoneyEmergencyWithdraw.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";
import {IHoneyIncomePoolStaking} from "./interfaces/IHoneyIncomePoolStaking.sol";

/// @title HoneyStakingPool
/// @notice CTR-012 — receives 5/70 of purchased BEE; users stake BEE in timed lots.
/// @dev Weight multipliers (basis points): 30d=1×, 90d=2×, 180d=3.5×.
///      Protocol reward float = `balance − totalPrincipal`. Daily: anyone may call
///      `releaseDaily` to send **1% of reward float** to IncomePool (once per GMT+8 day).
///      `deactivateUserLots` is InsuranceVault-only. Emergency withdraw cannot touch BEE/HONEY.
contract HoneyStakingPool is HoneyEmergencyWithdraw, HoneyWiringLock {
  using SafeERC20 for IERC20;

  IERC20 public immutable beeToken;
  IERC20 public immutable honeyToken;
  IHoneyRegistry public registry;
  IHoneyPositionRegistry public positionRegistry;

  /// @notice CTR-015 — receives daily 1% reward release; returns unused after settle.
  address public incomePool;
  /// @notice CTR-008 — sole caller of `deactivateUserLots`.
  address public insuranceVault;

  /// @notice Sum of non-withdrawn lot principals (protected — not part of daily release).
  uint256 public totalPrincipal;

  /// @notice Set once on insurance finalization — O(1) deactivation (HIP-08).
  /// @dev Lot-level `inactive` is deprecated for on-chain scans; off-chain may still read this flag.
  mapping(address => bool) public userLotsDeactivated;

  uint256 public totalBeeReleased;

  mapping(uint256 => uint256) public releasedBeeByDay;
  mapping(uint256 => bool) public releasedForDay;
  mapping(uint256 => bool) public sweptForDay;

  struct StakeLot {
    uint256 amount;
    uint256 unlockTime;
    uint256 weightMultiplierBps; // 10_000 = 1×
    bool withdrawn;
    bool inactive; // set when insurance request is finalized
  }

  mapping(address => StakeLot[]) public lots;

  uint256 public constant MULT_30D = 10_000; // 1.0×
  uint256 public constant MULT_90D = 20_000; // 2.0×
  uint256 public constant MULT_180D = 35_000; // 3.5×

  event RegistryUpdated(address indexed registry);
  event PositionRegistryUpdated(address indexed positionRegistry);
  event IncomePoolUpdated(address indexed previousPool, address indexed newPool);
  event InsuranceVaultUpdated(address indexed previousVault, address indexed newVault);
  event BeeReceived(address indexed from, uint256 amount);
  event Staked(address indexed user, uint256 indexed lotIndex, uint256 amount, uint256 unlockTime);
  event Unstaked(address indexed user, uint256 indexed lotIndex, uint256 amount);
  event LotsDeactivated(address indexed user, uint256 lotCount);
  event StakingReleased(uint256 indexed day, uint256 beeAmount, uint256 rewardBalanceBefore);
  event StakingUnusedSwept(uint256 indexed day, uint256 unusedBee);

  error Unauthorized();
  error InvalidDuration();
  error NotMatured();
  error AlreadyWithdrawn();
  error InsuranceExitLocked();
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

  modifier onlyInsuranceVault() {
    if (msg.sender != insuranceVault) revert Unauthorized();
    _;
  }

  constructor(
    address beeToken_,
    address honeyToken_,
    address registry_,
    address owner_
  ) HoneyEmergencyWithdraw(owner_) {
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

  function setPositionRegistry(address registry_) external onlyOwner whenWiringUnlocked {
    if (registry_ == address(0)) revert ZeroAddress();
    positionRegistry = IHoneyPositionRegistry(registry_);
    emit PositionRegistryUpdated(registry_);
  }

  function setIncomePool(address incomePool_) external onlyOwner whenWiringUnlocked {
    if (incomePool_ == address(0)) revert ZeroAddress();
    address previous = incomePool;
    incomePool = incomePool_;
    emit IncomePoolUpdated(previous, incomePool_);
  }

  function setInsuranceVault(address vault_) external onlyOwner whenWiringUnlocked {
    if (vault_ == address(0)) revert ZeroAddress();
    address previous = insuranceVault;
    insuranceVault = vault_;
    emit InsuranceVaultUpdated(previous, vault_);
  }

  /// @notice Receive protocol-routed BEE from Contribute (5% path) — reward float.
  function depositBee(uint256 amount) external onlyPeer {
    if (amount == 0) revert ZeroAmount();
    beeToken.safeTransferFrom(msg.sender, address(this), amount);
    emit BeeReceived(msg.sender, amount);
  }

  /// @notice User stakes BEE from wallet into a timed lot.
  /// @param durationDays Must be 30, 90, or 180.
  function stake(uint256 amount, uint256 durationDays) external nonReentrant returns (uint256 lotIndex) {
    if (amount == 0) revert ZeroAmount();
    _assertStakeAllowed(msg.sender);

    uint256 multiplier;
    if (durationDays == 30) multiplier = MULT_30D;
    else if (durationDays == 90) multiplier = MULT_90D;
    else if (durationDays == 180) multiplier = MULT_180D;
    else revert InvalidDuration();

    beeToken.safeTransferFrom(msg.sender, address(this), amount);
    totalPrincipal += amount;

    lotIndex = lots[msg.sender].length;
    lots[msg.sender].push(
      StakeLot({
        amount: amount,
        unlockTime: block.timestamp + durationDays * 1 days,
        weightMultiplierBps: multiplier,
        withdrawn: false,
        inactive: false
      })
    );

    emit Staked(msg.sender, lotIndex, amount, block.timestamp + durationDays * 1 days);
  }

  /// @notice Withdraw matured stake lot principal back to user wallet.
  function unstake(uint256 lotIndex) external nonReentrant {
    StakeLot storage lot = lots[msg.sender][lotIndex];
    if (lot.withdrawn) revert AlreadyWithdrawn();
    if (block.timestamp < lot.unlockTime) revert NotMatured();

    lot.withdrawn = true;
    totalPrincipal -= lot.amount;
    beeToken.safeTransfer(msg.sender, lot.amount);
    emit Unstaked(msg.sender, lotIndex, lot.amount);
  }

  /// @notice Mark member staking deactivated after insurance finalization (CTR-008 only).
  /// @dev O(1) user-level flag — avoids unbounded lot scans that can OOG and block claims (HIP-08).
  ///      `lots[i].inactive` is no longer written; use `userLotsDeactivated` / indexer on this event.
  function deactivateUserLots(address user) external onlyInsuranceVault {
    if (userLotsDeactivated[user]) {
      emit LotsDeactivated(user, lots[user].length);
      return;
    }
    userLotsDeactivated[user] = true;
    emit LotsDeactivated(user, lots[user].length);
  }

  /// @notice Whether a lot is treated as inactive (user-level deactivation or legacy per-lot flag).
  function isLotInactive(address user, uint256 lotIndex) external view returns (bool) {
    if (userLotsDeactivated[user]) return true;
    return lots[user][lotIndex].inactive;
  }

  /// @notice Protocol reward float available for daily 1% release (excludes locked principal).
  function rewardBalance() public view returns (uint256) {
    uint256 bal = beeToken.balanceOf(address(this));
    uint256 principal = totalPrincipal;
    return bal > principal ? bal - principal : 0;
  }

  /// @notice Preview today's 1% reward release without transferring.
  function previewRelease()
    external
    view
    returns (uint256 amount, uint256 rewardBal, uint256 totalBal)
  {
    rewardBal = rewardBalance();
    totalBal = beeToken.balanceOf(address(this));
    amount = (rewardBal * HoneyConstants.STAKING_DAILY_RATE_BPS) / HoneyConstants.BPS;
  }

  /// @notice Release 1% of reward float to IncomePool. Permissionless; once per GMT+8 day.
  /// @dev Idempotent: re-call the same GMT+8 day returns the prior amount without transferring again.
  function releaseDaily() external nonReentrant returns (uint256 amount) {
    uint256 protocolDay = HoneyProtocolDay.today();
    if (releasedForDay[protocolDay]) {
      return releasedBeeByDay[protocolDay];
    }

    address pool = incomePool;
    if (pool == address(0)) revert IncomePoolNotConfigured();

    uint256 rewardBefore = rewardBalance();
    amount = (rewardBefore * HoneyConstants.STAKING_DAILY_RATE_BPS) / HoneyConstants.BPS;
    if (amount == 0) revert ZeroRelease();

    releasedForDay[protocolDay] = true;
    releasedBeeByDay[protocolDay] = amount;
    totalBeeReleased += amount;

    beeToken.forceApprove(pool, amount);
    IHoneyIncomePoolStaking(pool).receiveStakingRelease(amount);
    emit StakingReleased(protocolDay, amount, rewardBefore);
  }

  /// @notice After BAT-004, return undistributed BEE from IncomePool to this pool.
  /// @dev Peer/keeper only. Once per GMT+8 day. Amount must be ≤ today's release.
  function sweepUnused(uint256 unusedBee) external onlyPeer nonReentrant {
    uint256 protocolDay = HoneyProtocolDay.today();
    if (!releasedForDay[protocolDay]) revert DayNotReleased();
    if (sweptForDay[protocolDay]) revert AlreadySwept();
    if (unusedBee > releasedBeeByDay[protocolDay]) revert ExcessExceedsReleased();

    address pool = incomePool;
    if (pool == address(0)) revert IncomePoolNotConfigured();

    sweptForDay[protocolDay] = true;
    if (unusedBee > 0) {
      IHoneyIncomePoolStaking(pool).returnStakingRemainder(unusedBee);
    }
    emit StakingUnusedSwept(protocolDay, unusedBee);
  }

  function lotCount(address user) external view returns (uint256) {
    return lots[user].length;
  }

  function poolBalance() external view returns (uint256 beeBalance) {
    beeBalance = beeToken.balanceOf(address(this));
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

  /// @notice Native BNB emergency withdraw disabled (pool should not hold BNB).
  function emergencyWithdrawBnb(address, uint256) external pure override {
    revert ProtectedToken();
  }

  function _assertStakeAllowed(address user) internal view {
    IHoneyPositionRegistry positions = positionRegistry;
    if (address(positions) == address(0)) return;
    if (positions.isContributeLocked(user)) revert InsuranceExitLocked();
  }
}
