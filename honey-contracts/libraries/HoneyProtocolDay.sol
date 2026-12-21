// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title HoneyProtocolDay
/// @notice A protocol day is the unix timestamp of 00:00:00 GMT+8.
/// @dev Daily release keys off the midnight of the block's GMT+8 calendar day.
library HoneyProtocolDay {
  /// @dev 00:00:00 GMT+8 == 16:00:00 UTC. Adding this offset lands those midnights on a unix day boundary.
  uint256 internal constant GMT8_OFFSET = 8 hours;

  /// @notice Unix timestamp of 00:00:00 GMT+8 for the calendar day containing `timestamp`.
  function startOfDayGmt8(uint256 timestamp) internal pure returns (uint256) {
    return ((timestamp + GMT8_OFFSET) / 1 days) * 1 days - GMT8_OFFSET;
  }

  /// @notice Unix timestamp of 00:00:00 GMT+8 for the block's calendar day.
  function today() internal view returns (uint256) {
    return startOfDayGmt8(block.timestamp);
  }
}
