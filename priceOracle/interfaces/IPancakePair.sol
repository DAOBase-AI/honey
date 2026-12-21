// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

/// @notice Minimal Pancake V2 pair surface (Reserve, Genesis, Contribute, oracle TWAP).
interface IPancakePair {
    function token0() external view returns (address);

    function token1() external view returns (address);

    function getReserves()
        external
        view
        returns (uint112 reserve0, uint112 reserve1, uint32 blockTimestampLast);

    function price0CumulativeLast() external view returns (uint256);

    function price1CumulativeLast() external view returns (uint256);

    /// @notice Mint LP from token balances above current reserves (Uniswap V2 style).
    function mint(address to) external returns (uint256 liquidity);
}
