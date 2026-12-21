// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IHoneyRegistry
/// @notice Central peer registry for cross-contract authorization (CTR-019).
/// @dev Contracts use `onlyPeer` modifiers to restrict keeper / protocol callbacks.
interface IHoneyRegistry {
  /// @return True when `account` is an authorized protocol contract (set by owner).
  function isPeer(address account) external view returns (bool);
}
