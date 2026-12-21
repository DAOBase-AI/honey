// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";

/// @title HoneyReferral
/// @notice CTR-003 — one permanent referrer per wallet.
/// @dev Apex address is pre-bound and serves as the root of the referral tree.
///      Users must bind a referrer before their first contribute (unless they are apex).
contract HoneyReferral is Ownable {
  address public apex;

  mapping(address => address) public referrerOf;
  mapping(address => bool) public isBound;

  event ApexUpdated(address indexed apex);
  event ReferrerBound(address indexed user, address indexed referrer);

  error ZeroAddress();
  error AlreadyBound();
  error InvalidReferrer();
  error SelfReferral();

  constructor(address owner_, address apex_) Ownable(owner_) {
    if (apex_ == address(0)) revert ZeroAddress();
    apex = apex_;
    isBound[apex_] = true;
  }

  function setApex(address newApex) external onlyOwner {
    if (newApex == address(0)) revert ZeroAddress();
    apex = newApex;
    isBound[newApex] = true;
    emit ApexUpdated(newApex);
  }

  /// @notice Bind referrer permanently. Referrer must already be bound.
  function bindReferrer(address referrer) external {
    if (isBound[msg.sender]) revert AlreadyBound();
    if (referrer == address(0)) revert ZeroAddress();
    if (referrer == msg.sender) revert SelfReferral();
    if (!isBound[referrer]) revert InvalidReferrer();

    referrerOf[msg.sender] = referrer;
    isBound[msg.sender] = true;
    emit ReferrerBound(msg.sender, referrer);
  }
}
