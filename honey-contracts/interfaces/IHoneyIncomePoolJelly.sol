// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal IncomePool surface used by RoyalJellyPool for daily release / unused sweeps.
interface IHoneyIncomePoolJelly {
  function receiveJellyRelease(uint256 beeAmount, uint256 honeyAmount) external;

  function returnJellyRemainder(uint256 beeAmount, uint256 honeyAmount) external;
}
