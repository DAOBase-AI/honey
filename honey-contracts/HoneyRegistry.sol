// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHoneyRegistry} from "./interfaces/IHoneyRegistry.sol";

/// @title HoneyRegistry
/// @notice CTR-019 — peer allowlist for protocol-to-protocol calls.
/// @dev Owner registers Contribute, Reserve, Escrow, IncomePool, PositionRegistry, etc.
///      as peers. Keepers and cross-contract callbacks verify `isPeer(msg.sender)`.
contract HoneyRegistry is Ownable, IHoneyRegistry {
  mapping(address => bool) private _peers;

  event PeerUpdated(address indexed peer, bool enabled);

  error ZeroAddress();

  constructor(address owner_) Ownable(owner_) {}

  /// @notice Add or remove a protocol contract from the peer set.
  function setPeer(address peer, bool enabled) external onlyOwner {
    if (peer == address(0)) revert ZeroAddress();
    _peers[peer] = enabled;
    emit PeerUpdated(peer, enabled);
  }

  /// @inheritdoc IHoneyRegistry
  function isPeer(address account) external view override returns (bool) {
    return _peers[account];
  }
}
