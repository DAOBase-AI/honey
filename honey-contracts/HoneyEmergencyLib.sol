// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title HoneyEmergencyLib
/// @notice Shared stuck-fund recovery helpers (no access control).
/// @dev Mixed into Ownable-only or Operable parents; callers must enforce `onlyOwner`.
abstract contract HoneyEmergencyLib is ReentrancyGuard {
  using SafeERC20 for IERC20;

  event EmergencyWithdrawal(address indexed token, address indexed recipient, uint256 amount);
  event EmergencyBnbWithdrawal(address indexed recipient, uint256 amount);

  error ZeroAddress();
  error ZeroAmount();
  error TransferFailed();

  function _emergencyWithdrawToken(address token, address recipient, uint256 amount) internal {
    if (token == address(0) || recipient == address(0)) revert ZeroAddress();
    if (amount == 0) revert ZeroAmount();
    IERC20(token).safeTransfer(recipient, amount);
    emit EmergencyWithdrawal(token, recipient, amount);
  }

  function _emergencyWithdrawBnb(address recipient, uint256 amount) internal {
    if (recipient == address(0)) revert ZeroAddress();
    if (amount == 0) revert ZeroAmount();
    (bool ok,) = recipient.call{value: amount}("");
    if (!ok) revert TransferFailed();
    emit EmergencyBnbWithdrawal(recipient, amount);
  }
}
