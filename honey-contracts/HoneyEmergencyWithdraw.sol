// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HoneyEmergencyLib} from "./HoneyEmergencyLib.sol";

/// @title HoneyEmergencyWithdraw
/// @notice Owner-only stuck-token recovery for fund-holding contracts (no operator role).
/// @dev Used by Reserve, Escrow, BeeBank, Staking, Jelly — recovery only, not admin-app ops.
///      For Contribute / IncomePool (need operator + recovery), use `HoneyOperableWithEmergency`.
abstract contract HoneyEmergencyWithdraw is Ownable, HoneyEmergencyLib {
  constructor(address owner_) Ownable(owner_) {}

  /// @notice Recover ERC20 (HONEY, BEE, etc.) sent to the contract by mistake.
  function emergencyWithdraw(address token, address recipient, uint256 amount)
    external
    virtual
    onlyOwner
    nonReentrant
  {
    _emergencyWithdrawToken(token, recipient, amount);
  }

  /// @notice Recover native BNB held by the contract.
  function emergencyWithdrawBnb(address recipient, uint256 amount)
    external
    virtual
    onlyOwner
    nonReentrant
  {
    _emergencyWithdrawBnb(recipient, amount);
  }
}
