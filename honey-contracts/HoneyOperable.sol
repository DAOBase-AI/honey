// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title HoneyOperable
/// @notice CTR-016 / ADM — owner-managed operator allowlist for admin-app wallet txs.
/// @dev Owner (multisig) retains ownership + `setOperator`. Operators may call day-to-day
///      parameter setters (`onlyOwnerOrOperator`) from a connected admin wallet without
///      holding ownership. Wiring / emergency / signer rotation / peer registry stay `onlyOwner`.
abstract contract HoneyOperable is Ownable {
  mapping(address => bool) public operators;

  event OperatorUpdated(address indexed account, bool enabled);

  error NotOperator();
  error OperatorZeroAddress();

  modifier onlyOwnerOrOperator() {
    if (msg.sender != owner() && !operators[msg.sender]) revert NotOperator();
    _;
  }

  /// @notice Grant or revoke operator (ConfigAdmin / Pauser / SignerAdmin wallet).
  function setOperator(address account, bool enabled) external onlyOwner {
    if (account == address(0)) revert OperatorZeroAddress();
    operators[account] = enabled;
    emit OperatorUpdated(account, enabled);
  }
}
