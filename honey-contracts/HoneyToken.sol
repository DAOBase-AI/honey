// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HoneyOperable} from "./HoneyOperable.sol";

/// @title HoneyToken
/// @notice CTR-001 — HONEY BEP-20; one-time 1B mint; sell-open / buy-gated public pair trades.
/// @dev Withdraw fees are enforced in HoneyIncomePool, not here.
///      Protocol contracts should be added to `protocolWhitelist` to bypass the buy gate.
///      Selling to the official pair is never paused. Buying stays owner-gated (timelock).
contract HoneyToken is ERC20, HoneyOperable {
  uint8 private constant TOKEN_DECIMALS = 18;
  uint256 public constant MAX_SUPPLY = 1_000_000_000 * (10 ** TOKEN_DECIMALS);

  address public pair; // Pancake HONEY/BEE pair

  bool public buyingEnabled; // public buys from pair disabled by default

  mapping(address => bool) public protocolWhitelist; // bypass pair buy gate

  event PairUpdated(address indexed pair);
  event BuyingEnabledSet(bool enabled);
  event ProtocolWhitelistUpdated(address indexed account, bool enabled);

  error InvalidAddress();
  error BuyingDisabled();
  error PairAlreadySet();

  /// @param initialHolder Receives full 1B supply and Ownable (use Genesis for atomic launch).
  constructor(address initialHolder) ERC20("HONEY", "HONEY") Ownable(initialHolder) {
    if (initialHolder == address(0)) revert InvalidAddress();
    _mint(initialHolder, MAX_SUPPLY);
  }

  function decimals() public pure override returns (uint8) {
    return TOKEN_DECIMALS;
  }

  /// @notice Wire official HONEY/BEE pair once (genesis). Cannot be changed afterward.
  function setPair(address newPair) external onlyOwner {
    if (newPair == address(0)) revert InvalidAddress();
    if (pair != address(0)) revert PairAlreadySet();
    pair = newPair;
    emit PairUpdated(newPair);
  }

  /// @notice Toggle public buys from the official pair (owner / timelock only).
  function setBuyingEnabled(bool enabled) external onlyOwner {
    buyingEnabled = enabled;
    emit BuyingEnabledSet(enabled);
  }

  /// @notice Protocol contract bypass — owner / timelock only.
  function setProtocolWhitelist(address account, bool enabled) external onlyOwner {
    protocolWhitelist[account] = enabled;
    emit ProtocolWhitelistUpdated(account, enabled);
  }

  /// @dev Buys from the official pair require buyingEnabled or protocolWhitelist.
  ///      Sells to the pair are unrestricted. Unofficial pools are not gated here.
  function _update(address from, address to, uint256 value) internal override {
    if (from == address(0) || to == address(0)) {
      super._update(from, to, value);
      return;
    }

    if (protocolWhitelist[from] || protocolWhitelist[to]) {
      super._update(from, to, value);
      return;
    }

    address pair_ = pair;
    if (pair_ != address(0) && from == pair_) {
      // Buy from pair → user wallet
      if (!buyingEnabled) revert BuyingDisabled();
    }

    super._update(from, to, value);
  }
}
