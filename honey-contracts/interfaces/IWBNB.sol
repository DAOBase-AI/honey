// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Wrapped BNB used by Pancake V3 pools.
interface IWBNB {
  function deposit() external payable;

  function withdraw(uint256 amount) external;
}
