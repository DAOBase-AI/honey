// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";

/// @title TeamLockVault
/// @notice Locks BEE deposits and releases them to one owner-designated wallet (HIP-41).
/// @dev Token is immutable BEE. Only `authorizedDepositors` may call `lockFunds`.
///      Every `lockFunds` call is its own schedule. Time is 30-day intervals, not
///      calendar months:
///        - cliff: 6 intervals (180 days) — nothing is releasable
///        - release: 18 intervals — tranche `k` (1..18) unlocks at
///          `start + 180 days + k * 30 days`
///        - fully vested at `start + 720 days`
///      Vested amount is `mulDiv(amount, unlockedTranches, 18)` (cumulative floor).
///      Intermediate unlocks are uneven floor steps (dust is not deferred as a flat
///      remainder). At tranche 18 the full `amount` vests. Per-slice `amount / 18`
///      is intentionally not used, because that would strand dust forever.
///      The owner may replace `withdrawer` but cannot shorten a schedule or
///      withdraw locked tokens. Fee-on-transfer and rebasing tokens are unsupported.
///      Tokens sent directly to this contract are not credited to any lock.
///      Batch withdraw takes caller-selected `lockIds` so a stuck lock cannot DoS others.
contract TeamLockVault is Ownable, ReentrancyGuard {
  using SafeERC20 for IERC20;

  /// @notice Length of one cliff step and one release tranche.
  uint256 public constant INTERVAL = 30 days;
  /// @notice Cliff length in `INTERVAL` steps (6 × 30 days).
  uint256 public constant CLIFF_INTERVALS = 6;
  /// @notice Number of equal release tranches after the cliff.
  uint256 public constant RELEASE_TRANCHES = 18;
  /// @notice No tokens are releasable for this long after a lock starts.
  uint256 public constant CLIFF_DURATION = CLIFF_INTERVALS * INTERVAL;
  /// @notice Release window after the cliff. The last tranche unlocks at the end.
  uint256 public constant RELEASE_DURATION = RELEASE_TRANCHES * INTERVAL;

  struct Lock {
    address token;
    uint64 startTime;
    address depositor;
    uint256 amount;
    uint256 withdrawn;
  }

  /// @notice Snapshot of one lock for explorers / frontends.
  struct LockInfo {
    uint256 lockId;
    address token;
    address depositor;
    uint256 amount;
    uint256 withdrawn;
    uint256 remaining;
    uint256 vested;
    uint256 releasable;
    uint256 startTime;
  }

  /// @notice Sole token accepted by `lockFunds` (BEE).
  IERC20 public immutable beeToken;

  /// @notice Wallet allowed to withdraw vested tokens.
  address public withdrawer;

  /// @notice Addresses allowed to open new locks (ops multisig / Timelock).
  mapping(address => bool) public authorizedDepositors;

  /// @notice Lifetime sum of amounts locked for each token (never decreases).
  mapping(address => uint256) public totalLocked;
  /// @notice Lifetime sum of amounts withdrawn for each token (never decreases).
  mapping(address => uint256) public totalWithdrawn;

  Lock[] private _locks;
  mapping(address => uint256[]) private _lockIdsByDepositor;

  event WithdrawerUpdated(address indexed previousWithdrawer, address indexed newWithdrawer);
  event DepositorUpdated(address indexed account, bool enabled);
  event FundsLocked(
    uint256 indexed lockId,
    address indexed token,
    address indexed depositor,
    uint256 amount,
    uint64 startTime
  );
  event FundsWithdrawn(
    uint256 indexed lockId, address indexed token, address indexed to, uint256 amount
  );

  error ZeroAddress();
  error ZeroAmount();
  error Unauthorized();
  error UnknownLock();
  error ShortTransfer(uint256 received, uint256 expected);
  error ExceedsReleasable(uint256 available, uint256 requested);

  modifier onlyWithdrawer() {
    if (msg.sender != withdrawer) revert Unauthorized();
    _;
  }

  /// @param beeToken_ Immutable BEE token; the only asset `lockFunds` accepts.
  /// @param owner_ Account that may designate withdrawer and authorized depositors.
  /// @param withdrawer_ Wallet that may withdraw vested tokens.
  /// @param initialDepositor_ Optional first authorized depositor (`address(0)` skips).
  constructor(address beeToken_, address owner_, address withdrawer_, address initialDepositor_)
    Ownable(owner_)
  {
    if (beeToken_ == address(0) || withdrawer_ == address(0)) revert ZeroAddress();
    beeToken = IERC20(beeToken_);
    withdrawer = withdrawer_;
    emit WithdrawerUpdated(address(0), withdrawer_);
    if (initialDepositor_ != address(0)) {
      authorizedDepositors[initialDepositor_] = true;
      emit DepositorUpdated(initialDepositor_, true);
    }
  }

  /// @notice Designate the wallet that may withdraw vested tokens.
  function setWithdrawer(address newWithdrawer) external onlyOwner {
    if (newWithdrawer == address(0)) revert ZeroAddress();
    address previous = withdrawer;
    withdrawer = newWithdrawer;
    emit WithdrawerUpdated(previous, newWithdrawer);
  }

  /// @notice Grant or revoke permission to open BEE locks (ops multisig / Timelock).
  function setAuthorizedDepositor(address account, bool enabled) external onlyOwner {
    if (account == address(0)) revert ZeroAddress();
    authorizedDepositors[account] = enabled;
    emit DepositorUpdated(account, enabled);
  }

  /// @notice Pull `amount` of BEE into a new, independent lock.
  /// @dev Caller must be an authorized depositor and approve this contract. The locked
  ///      amount is `amount`; BEE must deliver at least that much (no transfer fee).
  /// @return lockId Id of the new lock. The first lock is 0.
  function lockFunds(uint256 amount) external nonReentrant returns (uint256 lockId) {
    if (!authorizedDepositors[msg.sender]) revert Unauthorized();
    if (amount == 0) revert ZeroAmount();

    IERC20 bee = beeToken;
    uint256 balanceBefore = bee.balanceOf(address(this));
    bee.safeTransferFrom(msg.sender, address(this), amount);
    uint256 received = bee.balanceOf(address(this)) - balanceBefore;
    if (received < amount) revert ShortTransfer(received, amount);

    lockId = _locks.length;
    uint64 startTime = uint64(block.timestamp);
    address token = address(bee);
    _locks.push(
      Lock({
        token: token,
        startTime: startTime,
        depositor: msg.sender,
        amount: amount,
        withdrawn: 0
      })
    );
    _lockIdsByDepositor[msg.sender].push(lockId);
    totalLocked[token] += amount;

    emit FundsLocked(lockId, token, msg.sender, amount, startTime);
  }

  /// @notice Withdraw `amount` of one lock's currently releasable balance to `withdrawer`.
  function withdraw(uint256 lockId, uint256 amount) external nonReentrant onlyWithdrawer {
    if (amount == 0) revert ZeroAmount();
    _withdraw(lockId, amount);
  }

  /// @notice Withdraw the full currently releasable balance of one lock to `withdrawer`.
  /// @return amount Tokens transferred.
  function withdrawAvailable(uint256 lockId)
    external
    nonReentrant
    onlyWithdrawer
    returns (uint256 amount)
  {
    amount = _releasable(_lock(lockId));
    if (amount == 0) revert ZeroAmount();
    _withdraw(lockId, amount);
  }

  /// @notice Withdraw currently releasable balances for the given lock ids (HIP-41).
  /// @dev Caller selects which locks to include. Skips ids with zero releasable.
  ///      Reverts if no selected lock pays out. Emits one `FundsWithdrawn` per payout.
  /// @return withdrawnLockCount Number of locks that transferred tokens.
  function withdrawAvailable(uint256[] calldata lockIds)
    external
    nonReentrant
    onlyWithdrawer
    returns (uint256 withdrawnLockCount)
  {
    address to = withdrawer;
    uint256 len = lockIds.length;
    for (uint256 i = 0; i < len; ++i) {
      uint256 lockId = lockIds[i];
      Lock storage lock = _lock(lockId);
      uint256 amount = _releasable(lock);
      if (amount == 0) continue;

      lock.withdrawn += amount;
      totalWithdrawn[lock.token] += amount;
      IERC20(lock.token).safeTransfer(to, amount);
      emit FundsWithdrawn(lockId, lock.token, to, amount);
      ++withdrawnLockCount;
    }
    if (withdrawnLockCount == 0) revert ZeroAmount();
  }

  /// @notice Tokens still held across all locks for `token` (`totalLocked - totalWithdrawn`).
  function totalRemaining(address token) external view returns (uint256) {
    return totalLocked[token] - totalWithdrawn[token];
  }

  function lockCount() external view returns (uint256) {
    return _locks.length;
  }

  /// @notice Every lock id ever created, in ascending order (`0 .. lockCount-1`).
  function getLockIds() external view returns (uint256[] memory ids) {
    uint256 count = _locks.length;
    ids = new uint256[](count);
    for (uint256 i = 0; i < count; ++i) {
      ids[i] = i;
    }
  }

  /// @notice Lock ids created by `depositor`, in creation order.
  function lockIdsOf(address depositor) external view returns (uint256[] memory) {
    return _lockIdsByDepositor[depositor];
  }

  /// @notice Lock ids that still hold tokens (`amount > withdrawn`).
  function getActiveLockIds() external view returns (uint256[] memory ids) {
    uint256 count = _locks.length;
    uint256 active = 0;
    for (uint256 i = 0; i < count; ++i) {
      if (_locks[i].amount > _locks[i].withdrawn) ++active;
    }

    ids = new uint256[](active);
    uint256 cursor = 0;
    for (uint256 i = 0; i < count; ++i) {
      if (_locks[i].amount > _locks[i].withdrawn) {
        ids[cursor] = i;
        ++cursor;
      }
    }
  }

  function getLock(uint256 lockId)
    external
    view
    returns (address token, address depositor, uint256 amount, uint256 withdrawn, uint256 startTime)
  {
    Lock storage lock = _lock(lockId);
    return (lock.token, lock.depositor, lock.amount, lock.withdrawn, lock.startTime);
  }

  /// @notice One lock with remaining / vested / releasable computed at the current block.
  function getLockInfo(uint256 lockId) external view returns (LockInfo memory) {
    return _info(lockId, _lock(lockId));
  }

  /// @notice Page through every lock. Pass `offset = 0` and `limit = lockCount()` for a full dump.
  /// @dev If `offset >= lockCount`, returns an empty array. `limit` is capped to the remaining
  ///      locks so callers do not need an exact page size.
  function getLocks(uint256 offset, uint256 limit) external view returns (LockInfo[] memory locks) {
    uint256 count = _locks.length;
    if (offset >= count || limit == 0) {
      return new LockInfo[](0);
    }

    uint256 end = offset + limit;
    if (end > count) end = count;
    uint256 size = end - offset;
    locks = new LockInfo[](size);
    for (uint256 i = 0; i < size; ++i) {
      uint256 lockId = offset + i;
      locks[i] = _info(lockId, _locks[lockId]);
    }
  }

  /// @notice Full snapshot of every lock. Prefer `getLocks` if the vault grows large.
  function getAllLocks() external view returns (LockInfo[] memory locks) {
    uint256 count = _locks.length;
    locks = new LockInfo[](count);
    for (uint256 i = 0; i < count; ++i) {
      locks[i] = _info(i, _locks[i]);
    }
  }

  /// @notice Tokens still held by one lock (`amount - withdrawn`).
  function remaining(uint256 lockId) external view returns (uint256) {
    Lock storage lock = _lock(lockId);
    return lock.amount - lock.withdrawn;
  }

  /// @notice How many 30-day release tranches have unlocked (0 during the cliff, max 18).
  function unlockedTranches(uint256 lockId) external view returns (uint256) {
    return _unlockedTranches(_lock(lockId).startTime);
  }

  /// @notice Gross vested amount, including tokens already withdrawn.
  function vestedAmount(uint256 lockId) external view returns (uint256) {
    return _vested(_lock(lockId));
  }

  /// @notice Vested tokens not yet withdrawn.
  function releasable(uint256 lockId) external view returns (uint256) {
    return _releasable(_lock(lockId));
  }

  function _withdraw(uint256 lockId, uint256 amount) internal {
    Lock storage lock = _lock(lockId);
    uint256 available = _releasable(lock);
    if (amount > available) revert ExceedsReleasable(available, amount);

    lock.withdrawn += amount;
    totalWithdrawn[lock.token] += amount;
    IERC20(lock.token).safeTransfer(withdrawer, amount);
    emit FundsWithdrawn(lockId, lock.token, withdrawer, amount);
  }

  function _lock(uint256 lockId) internal view returns (Lock storage lock) {
    if (lockId >= _locks.length) revert UnknownLock();
    lock = _locks[lockId];
  }

  function _info(uint256 lockId, Lock storage lock) internal view returns (LockInfo memory info) {
    uint256 vested = _vested(lock);
    uint256 withdrawn = lock.withdrawn;
    info = LockInfo({
      lockId: lockId,
      token: lock.token,
      depositor: lock.depositor,
      amount: lock.amount,
      withdrawn: withdrawn,
      remaining: lock.amount - withdrawn,
      vested: vested,
      releasable: vested > withdrawn ? vested - withdrawn : 0,
      startTime: lock.startTime
    });
  }

  function _releasable(Lock storage lock) internal view returns (uint256) {
    uint256 vested = _vested(lock);
    if (vested <= lock.withdrawn) return 0;
    return vested - lock.withdrawn;
  }

  function _vested(Lock storage lock) internal view returns (uint256) {
    uint256 tranches = _unlockedTranches(lock.startTime);
    if (tranches == 0) return 0;
    if (tranches >= RELEASE_TRANCHES) return lock.amount;
    return Math.mulDiv(lock.amount, tranches, RELEASE_TRANCHES);
  }

  /// @dev Tranche 1 unlocks one interval after the cliff, not on the cliff itself.
  function _unlockedTranches(uint64 startTime) internal view returns (uint256) {
    uint256 cliffEnd = uint256(startTime) + CLIFF_DURATION;
    if (block.timestamp < cliffEnd) return 0;
    uint256 tranches = (block.timestamp - cliffEnd) / INTERVAL;
    if (tranches > RELEASE_TRANCHES) return RELEASE_TRANCHES;
    return tranches;
  }
}
