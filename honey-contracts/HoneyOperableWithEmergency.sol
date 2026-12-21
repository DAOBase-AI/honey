// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HoneyOperable} from "./HoneyOperable.sol";
import {HoneyEmergencyLib} from "./HoneyEmergencyLib.sol";

/// @title HoneyOperableWithEmergency
/// @notice Admin-app operator (`HoneyOperable`) + owner-only emergency recovery.
/// @dev Separate from `HoneyEmergencyWithdraw` so fund-only contracts do not get an
///      operator allowlist. Emergency stays `onlyOwner` — operators cannot drain.
abstract contract HoneyOperableWithEmergency is HoneyOperable, HoneyEmergencyLib {
  constructor(address owner_) Ownable(owner_) {}

  /// @notice Recover ERC20 sent to the contract by mistake (owner only).
  function emergencyWithdraw(address token, address recipient, uint256 amount)
    external
    virtual
    onlyOwner
    nonReentrant
  {
    _emergencyWithdrawToken(token, recipient, amount);
  }

  /// @notice Recover native BNB held by the contract (owner only).
  function emergencyWithdrawBnb(address recipient, uint256 amount)
    external
    virtual
    onlyOwner
    nonReentrant
  {
    _emergencyWithdrawBnb(recipient, amount);
  }
}
