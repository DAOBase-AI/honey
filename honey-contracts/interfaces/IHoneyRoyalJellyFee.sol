// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal Royal Jelly surface used by IncomePool for HONEY fee custody.
interface IHoneyRoyalJellyFee {
  function depositHoneyFee(uint256 amount) external;
}
