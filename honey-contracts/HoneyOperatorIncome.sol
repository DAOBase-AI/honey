// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {HoneyConstants} from "./libraries/HoneyConstants.sol";

/// @title HoneyOperatorIncome
/// @notice Owner-managed fee splitter for ops HONEY fee income.
/// @dev Typical wiring:
///        - `HoneyIncomePool.opsFeeWallet` → this contract; IncomePool calls `deposit`
///          for the HONEY withdraw ops fee (10%)
///      Does **not** receive insurance-vault surplus BNB — that goes to the 2nd vault Safe
///      via `HoneyInsuranceVault.surplusReceiver`.
///      Native BNB is allocated in `receive()`. ERC20 may also arrive via plain transfer
///      and is allocated by permissionless `allocate(token)` (or on `withdraw`).
///      Shares use basis points and must sum to `HoneyConstants.BPS` (10_000) whenever
///      allocating. Changing shares only affects future allocations; already-credited
///      claimable balances are unchanged.
contract HoneyOperatorIncome is Ownable, ReentrancyGuard {
  using SafeERC20 for IERC20;

  /// @dev Sentinel token address for native BNB claimables / allocate accounting.
  address public constant NATIVE_TOKEN = address(0);

  uint256 public constant MAX_RECIPIENTS = 20;

  address[] private _recipients;
  mapping(address => uint16) public shareBps; // 0 = not a recipient
  mapping(address => uint256) private _recipientIndex; // 1-based; 0 = absent
  uint256 public totalShareBps;

  /// @dev claimable[account][token]; token = NATIVE_TOKEN for BNB.
  mapping(address => mapping(address => uint256)) public claimable;
  /// @dev Sum of claimable balances per token (still held by this contract).
  mapping(address => uint256) public totalClaimable;

  event RecipientUpdated(address indexed account, uint16 shareBps, uint256 totalShareBps);
  event RecipientRemoved(address indexed account, uint256 totalShareBps);
  event Allocated(address indexed token, uint256 amount, uint256 recipientCount);
  event Withdrawn(address indexed account, address indexed token, uint256 amount);

  error InvalidAddress();
  error InvalidShare();
  error SharesNotFull();
  error NoRecipients();
  error NothingToAllocate();
  error NothingToWithdraw();
  error TooManyRecipients();
  error TransferFailed();
  error NotRecipient();

  constructor(address owner_) Ownable(owner_) {
    if (owner_ == address(0)) revert InvalidAddress();
  }

  /// @notice Allocate incoming native BNB across current recipients by share.
  /// @dev If shares are unset / incomplete, BNB stays unallocated (claimable via `allocate`
  ///      after configuration) so contribute surplus forwards do not revert.
  receive() external payable nonReentrant {
    if (msg.value == 0) return;
    if (_recipients.length == 0 || totalShareBps != HoneyConstants.BPS) return;
    _allocate(NATIVE_TOKEN, msg.value);
  }

  /// @notice Add or update a recipient share (BPS). Share `0` removes the recipient.
  /// @dev Prefer `setRecipients` for atomic rebalances. Allocations revert until
  ///      `totalShareBps == 10_000` with at least one recipient.
  function setRecipient(address account, uint16 shareBps_) external onlyOwner {
    if (account == address(0)) revert InvalidAddress();

    uint16 previous = shareBps[account];
    if (shareBps_ == 0) {
      if (previous == 0) revert NotRecipient();
      _removeRecipient(account);
      emit RecipientRemoved(account, totalShareBps);
      return;
    }

    if (previous == 0) {
      if (_recipients.length >= MAX_RECIPIENTS) revert TooManyRecipients();
      _recipients.push(account);
      _recipientIndex[account] = _recipients.length; // 1-based
      totalShareBps += shareBps_;
    } else {
      totalShareBps = totalShareBps - previous + shareBps_;
    }

    shareBps[account] = shareBps_;
    emit RecipientUpdated(account, shareBps_, totalShareBps);
  }

  /// @notice Replace the full recipient set in one tx. Shares must sum to 10_000.
  function setRecipients(address[] calldata accounts, uint16[] calldata sharesBps_)
    external
    onlyOwner
  {
    uint256 n = accounts.length;
    if (n != sharesBps_.length) revert InvalidShare();
    if (n == 0) revert NoRecipients();
    if (n > MAX_RECIPIENTS) revert TooManyRecipients();

    // Clear existing.
    uint256 existing = _recipients.length;
    for (uint256 i = 0; i < existing; ) {
      address prev = _recipients[i];
      shareBps[prev] = 0;
      _recipientIndex[prev] = 0;
      unchecked {
        ++i;
      }
    }
    delete _recipients;
    totalShareBps = 0;

    uint256 sum;
    for (uint256 i = 0; i < n; ) {
      address account = accounts[i];
      uint16 bps = sharesBps_[i];
      if (account == address(0)) revert InvalidAddress();
      if (bps == 0) revert InvalidShare();
      if (_recipientIndex[account] != 0) revert InvalidShare(); // duplicate

      _recipients.push(account);
      _recipientIndex[account] = _recipients.length;
      shareBps[account] = bps;
      sum += bps;
      unchecked {
        ++i;
      }
    }

    if (sum != HoneyConstants.BPS) revert SharesNotFull();
    totalShareBps = sum;

    for (uint256 i = 0; i < n; ) {
      emit RecipientUpdated(accounts[i], sharesBps_[i], sum);
      unchecked {
        ++i;
      }
    }
  }

  /// @notice Credit unallocated ERC20 (or BNB) balance to recipients by current shares.
  /// @dev For ERC20, covers plain `transfer` inflows (e.g. IncomePool ops fee).
  ///      `token = address(0)` allocates surplus native BNB.
  function allocate(address token) external nonReentrant {
    uint256 amount = _unallocated(token);
    if (amount == 0) revert NothingToAllocate();
    _allocate(token, amount);
  }

  /// @notice Pull `amount` of ERC20 from caller, then allocate by current shares.
  /// @dev When shares are incomplete, tokens stay unallocated (HIP-17) — same as BNB `receive()`.
  function deposit(address token, uint256 amount) external nonReentrant {
    if (token == NATIVE_TOKEN) revert InvalidAddress();
    if (amount == 0) revert NothingToAllocate();
    IERC20(token).safeTransferFrom(msg.sender, address(this), amount);
    if (_recipients.length == 0 || totalShareBps != HoneyConstants.BPS) return;
    _allocate(token, amount);
  }

  /// @notice Withdraw claimable balance of `token` (`address(0)` = BNB) to caller.
  function withdraw(address token) external nonReentrant {
    // Sweep unallocated balance only when shares are complete (HIP-17).
    if (_recipients.length != 0 && totalShareBps == HoneyConstants.BPS) {
      uint256 pending = _unallocated(token);
      if (pending != 0) {
        _allocate(token, pending);
      }
    }

    uint256 amount = claimable[msg.sender][token];
    if (amount == 0) revert NothingToWithdraw();

    claimable[msg.sender][token] = 0;
    totalClaimable[token] -= amount;

    if (token == NATIVE_TOKEN) {
      (bool ok,) = msg.sender.call{value: amount}("");
      if (!ok) revert TransferFailed();
    } else {
      IERC20(token).safeTransfer(msg.sender, amount);
    }

    emit Withdrawn(msg.sender, token, amount);
  }

  function recipients() external view returns (address[] memory) {
    return _recipients;
  }

  function recipientCount() external view returns (uint256) {
    return _recipients.length;
  }

  function unallocated(address token) external view returns (uint256) {
    return _unallocated(token);
  }

  function _unallocated(address token) internal view returns (uint256) {
    uint256 balance = token == NATIVE_TOKEN
      ? address(this).balance
      : IERC20(token).balanceOf(address(this));
    uint256 reserved = totalClaimable[token];
    return balance > reserved ? balance - reserved : 0;
  }

  function _allocate(address token, uint256 amount) internal {
    uint256 n = _recipients.length;
    if (n == 0) revert NoRecipients();
    if (totalShareBps != HoneyConstants.BPS) revert SharesNotFull();

    uint256 distributed;
    for (uint256 i = 0; i < n; ) {
      address account = _recipients[i];
      uint256 slice;
      if (i + 1 == n) {
        // Last recipient absorbs dust from integer division.
        slice = amount - distributed;
      } else {
        slice = (amount * shareBps[account]) / HoneyConstants.BPS;
        distributed += slice;
      }
      if (slice != 0) {
        claimable[account][token] += slice;
      }
      unchecked {
        ++i;
      }
    }

    totalClaimable[token] += amount;
    emit Allocated(token, amount, n);
  }

  function _removeRecipient(address account) internal {
    uint256 idx1 = _recipientIndex[account];
    uint256 idx = idx1 - 1;
    uint256 last = _recipients.length - 1;

    totalShareBps -= shareBps[account];
    shareBps[account] = 0;
    _recipientIndex[account] = 0;

    if (idx != last) {
      address moved = _recipients[last];
      _recipients[idx] = moved;
      _recipientIndex[moved] = idx1;
    }
    _recipients.pop();
  }
}
