// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IHoneyPriceOracle
/// @notice Consumer API for on-chain USD prices. Implemented by `BeeHoneyPriceOracle`
///         in the sibling `priceOracle/` package (Pancake TWAP + Chainlink BNB/USD).
/// @dev All USD values are 1e18. Token amounts are native wei. Contribute needs BNB/USD
///      (no V2 warmup). Income withdraw needs HONEY/BEE USD (warm V2 ring).
interface IHoneyPriceOracle {
  /// @notice USD (1e18) per 1 whole BNB
  function getBnbUsdPrice() external view returns (uint256);

  /// @notice USD (1e18) per 1 whole BEE
  function getBeeUsdPrice() external view returns (uint256);

  /// @notice Whole-token WBNB per whole-token BEE from the 24h V3 TWAP, scaled 1e18.
  /// @dev Same source/math as the BEE leg inside `getBeeUsdPrice` (no Chainlink).
  function getBeeWbnbTwap1e18() external view returns (uint256);

  /// @notice Pancake V3 BEE/WBNB pool used for the BEE TWAP leg (ladder must wire the same pool).
  function beeWbnbV3Pool() external view returns (address);

  /// @notice USD (1e18) per 1 whole HONEY
  function getHoneyUsdPrice() external view returns (uint256);

  /// @notice USD (1e18) value of `bnbAmount` wei
  function consultBnbUsd(uint256 bnbAmount) external view returns (uint256);

  /// @notice USD (1e18) value of `beeAmount` wei
  function consultBeeUsd(uint256 beeAmount) external view returns (uint256);

  /// @notice USD (1e18) value of `honeyAmount` wei
  function consultHoneyUsd(uint256 honeyAmount) external view returns (uint256);

  /// @notice BNB wei for `usdAmount` (1e18 USD)
  function usdToBnb(uint256 usdAmount) external view returns (uint256);

  function isOracleReady() external view returns (bool);
}
