// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal HoneyToken surface for Contribute Scheme B HONEY-leg branching.
interface IHoneyBuyingGate {
  function buyingEnabled() external view returns (bool);
}
