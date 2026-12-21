// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPancakeRouter02} from "./interfaces/IPancakeRouter02.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";
import {HoneyEmergencyWithdraw} from "./HoneyEmergencyWithdraw.sol";
import {HoneyWiringLock} from "./HoneyWiringLock.sol";

/// @title HoneyBeeBank
/// @notice CTR-010 — ops-funded BEE treasury; swaps BEE → HONEY into Reserve on each contribute.
/// @dev This is **separate** from the user's 70% BNB buy path. Contribute sizes the pull from
///      oracle USD (`pullBps` of deposit USD ÷ BEE TWAP) and passes an oracle-derived
///      `minHoneyOut`. Monthly pulls are capped by `monthlyCapBee` (30-day periods from
///      `genesisTime`). Cap / balance shortfalls skip or partial-pull — never revert contribute.
contract HoneyBeeBank is HoneyEmergencyWithdraw, HoneyWiringLock {
  using SafeERC20 for IERC20;

  IERC20 public immutable beeToken;
  IERC20 public immutable honeyToken;

  address public contribute; // CTR-004 — sole pull caller
  IPancakeRouter02 public router;
  address public reserve; // CTR-006 receives swapped HONEY

  /// @notice Pull ratio in BPS of deposit USD-equiv. Only increasable; max 10_000.
  uint256 public pullBps = HoneyConstants.BEE_BANK_PULL_BPS;
  /// @notice Max BEE pullable per 30-day period starting at `genesisTime`.
  uint256 public monthlyCapBee = 20_400_000 ether;
  uint256 public immutable genesisTime;
  mapping(uint256 => uint256) public monthlyPulledBee;

  event ContributeUpdated(address indexed contribute);
  event RouterUpdated(address indexed router);
  event ReserveUpdated(address indexed reserve);
  event PullBpsUpdated(uint256 previousBps, uint256 newBps);
  event MonthlyCapBeeUpdated(uint256 previousCap, uint256 newCap);
  event BeePulled(address indexed contribute, uint256 beeAmount, uint256 honeyToReserve);

  error Unauthorized();
  error InsufficientHoneyOut();
  error PullBpsNotIncreasing();
  error PullBpsTooHigh();
  error MonthlyCapExceeded();

  modifier onlyContribute() {
    if (msg.sender != contribute) revert Unauthorized();
    _;
  }

  constructor(address beeToken_, address honeyToken_, address owner_) HoneyEmergencyWithdraw(owner_) {
    if (beeToken_ == address(0) || honeyToken_ == address(0)) {
      revert ZeroAddress();
    }
    beeToken = IERC20(beeToken_);
    honeyToken = IERC20(honeyToken_);
    genesisTime = block.timestamp;
  }

  function lockWiring() external onlyOwner {
    _lockWiring();
  }

  function setContribute(address contribute_) external onlyOwner whenWiringUnlocked {
    if (contribute_ == address(0)) revert ZeroAddress();
    contribute = contribute_;
    emit ContributeUpdated(contribute_);
  }

  function setRouter(address router_) external onlyOwner whenWiringUnlocked {
    if (router_ == address(0)) revert ZeroAddress();
    router = IPancakeRouter02(router_);
    emit RouterUpdated(router_);
  }

  function setReserve(address reserve_) external onlyOwner whenWiringUnlocked {
    if (reserve_ == address(0)) revert ZeroAddress();
    reserve = reserve_;
    emit ReserveUpdated(reserve_);
  }

  /// @notice Raise pull ratio (only up). Owner / timelock.
  function setPullBps(uint256 newBps) external onlyOwner {
    if (newBps > HoneyConstants.BPS) revert PullBpsTooHigh();
    if (newBps < pullBps) revert PullBpsNotIncreasing();
    uint256 previous = pullBps;
    pullBps = newBps;
    emit PullBpsUpdated(previous, newBps);
  }

  /// @notice Update monthly BEE pull cap. Owner / timelock.
  function setMonthlyCapBee(uint256 newCap) external onlyOwner {
    uint256 previous = monthlyCapBee;
    monthlyCapBee = newCap;
    emit MonthlyCapBeeUpdated(previous, newCap);
  }

  /// @notice Current 30-day period index since genesis.
  function currentMonthIndex() public view returns (uint256) {
    return (block.timestamp - genesisTime) / 30 days;
  }

  /// @notice Remaining BEE pullable this month (cap − pulled).
  function remainingMonthlyCap() public view returns (uint256) {
    uint256 pulled = monthlyPulledBee[currentMonthIndex()];
    uint256 cap = monthlyCapBee;
    return pulled >= cap ? 0 : cap - pulled;
  }

  /// @notice Pull BEE from bank inventory, swap to HONEY, deliver to Reserve.
  /// @dev Enforces `monthlyCapBee` on-chain (not only in Contribute) so concurrent
  ///      pulls cannot exceed the monthly budget.
  /// @param beeAmount BEE to pull; Contribute derives this from deposit USD and buy-path BEE.
  /// @param minHoneyOut Minimum HONEY delivered to Reserve (slippage guard).
  function pullAndBuyback(uint256 beeAmount, uint256 minHoneyOut) external onlyContribute nonReentrant {
    if (beeAmount == 0) revert ZeroAmount();
    address reserve_ = reserve;
    if (reserve_ == address(0) || address(router) == address(0)) revert ZeroAddress();

    if (beeToken.balanceOf(address(this)) < beeAmount) revert ZeroAmount();

    uint256 month = currentMonthIndex();
    uint256 pulled = monthlyPulledBee[month];
    if (pulled + beeAmount > monthlyCapBee) revert MonthlyCapExceeded();
    monthlyPulledBee[month] = pulled + beeAmount;

    address[] memory path = new address[](2);
    path[0] = address(beeToken);
    path[1] = address(honeyToken);

    uint256 honeyBefore = honeyToken.balanceOf(reserve_);
    beeToken.forceApprove(address(router), beeAmount);
    router.swapExactTokensForTokensSupportingFeeOnTransferTokens(
      beeAmount, minHoneyOut, path, reserve_, block.timestamp + 300
    );
    uint256 honeyOut = honeyToken.balanceOf(reserve_) - honeyBefore;
    if (honeyOut < minHoneyOut) revert InsufficientHoneyOut();

    emit BeePulled(msg.sender, beeAmount, honeyOut);
  }

  /// @notice Current BEE inventory available for buyback pulls.
  function bankBalance() external view returns (uint256) {
    return beeToken.balanceOf(address(this));
  }
}
