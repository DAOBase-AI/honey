// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice Minimal IncomePool surface used by StakingPool for daily release / unused sweeps.
interface IHoneyIncomePoolStaking {
  function receiveStakingRelease(uint256 beeAmount) external;

  function returnStakingRemainder(uint256 beeAmount) external;
}
