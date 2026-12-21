// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title HoneyWiringLock
/// @notice Irreversible freeze for A-tier address wiring after deployment soak.
/// @dev Host contracts expose `lockWiring() external onlyOwner { _lockWiring(); }`.
///      While unlocked, A-tier setters work; after lock they revert via `whenWiringUnlocked`.
abstract contract HoneyWiringLock {
  bool public wiringLocked;

  event WiringLocked();

  error WiringAlreadyLocked();
  error WiringIsLocked();

  modifier whenWiringUnlocked() {
    if (wiringLocked) revert WiringIsLocked();
    _;
  }

  function _lockWiring() internal {
    if (wiringLocked) revert WiringAlreadyLocked();
    wiringLocked = true;
    emit WiringLocked();
  }
}
