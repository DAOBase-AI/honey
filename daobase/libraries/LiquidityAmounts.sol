// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.28;

import {FullMath} from "./FullMath.sol";

/// @title Liquidity amount functions (Uniswap / Pancake V3 periphery, adapted to local FullMath).
library LiquidityAmounts {
  uint8 internal constant RESOLUTION = 96;
  uint256 internal constant Q96 = 0x1000000000000000000000000;

  function toUint128(uint256 x) private pure returns (uint128 y) {
    require((y = uint128(x)) == x);
  }

  /// @dev Uncapped (uint256) form — used so in-range budgeting can min() before casting (DBL-25).
  function liquidityForAmount0(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint256 amount0)
    private
    pure
    returns (uint256 liquidity)
  {
    if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
    uint256 intermediate = FullMath.mulDiv(sqrtRatioAX96, sqrtRatioBX96, Q96);
    return FullMath.mulDiv(amount0, intermediate, sqrtRatioBX96 - sqrtRatioAX96);
  }

  function liquidityForAmount1(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint256 amount1)
    private
    pure
    returns (uint256 liquidity)
  {
    if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
    return FullMath.mulDiv(amount1, Q96, sqrtRatioBX96 - sqrtRatioAX96);
  }

  function getLiquidityForAmount0(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint256 amount0)
    public
    pure
    returns (uint128 liquidity)
  {
    return toUint128(liquidityForAmount0(sqrtRatioAX96, sqrtRatioBX96, amount0));
  }

  function getLiquidityForAmount1(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint256 amount1)
    public
    pure
    returns (uint128 liquidity)
  {
    return toUint128(liquidityForAmount1(sqrtRatioAX96, sqrtRatioBX96, amount1));
  }

  function getLiquidityForAmounts(
    uint160 sqrtRatioX96,
    uint160 sqrtRatioAX96,
    uint160 sqrtRatioBX96,
    uint256 amount0,
    uint256 amount1
  ) public pure returns (uint128 liquidity) {
    if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);

    if (sqrtRatioX96 <= sqrtRatioAX96) {
      liquidity = toUint128(liquidityForAmount0(sqrtRatioAX96, sqrtRatioBX96, amount0));
    } else if (sqrtRatioX96 < sqrtRatioBX96) {
      // DBL-25: compute both sides in uint256 and min before casting so an unconstrained
      // near-boundary side cannot overflow while the binding side is still valid.
      uint256 liquidity0 = liquidityForAmount0(sqrtRatioX96, sqrtRatioBX96, amount0);
      uint256 liquidity1 = liquidityForAmount1(sqrtRatioAX96, sqrtRatioX96, amount1);
      liquidity = toUint128(liquidity0 < liquidity1 ? liquidity0 : liquidity1);
    } else {
      liquidity = toUint128(liquidityForAmount1(sqrtRatioAX96, sqrtRatioBX96, amount1));
    }
  }

  function getAmount0ForLiquidity(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint128 liquidity)
    public
    pure
    returns (uint256 amount0)
  {
    if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
    return FullMath.mulDiv(uint256(liquidity) << RESOLUTION, sqrtRatioBX96 - sqrtRatioAX96, sqrtRatioBX96)
      / sqrtRatioAX96;
  }

  function getAmount1ForLiquidity(uint160 sqrtRatioAX96, uint160 sqrtRatioBX96, uint128 liquidity)
    public
    pure
    returns (uint256 amount1)
  {
    if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);
    return FullMath.mulDiv(liquidity, sqrtRatioBX96 - sqrtRatioAX96, Q96);
  }

  function getAmountsForLiquidity(
    uint160 sqrtRatioX96,
    uint160 sqrtRatioAX96,
    uint160 sqrtRatioBX96,
    uint128 liquidity
  ) public pure returns (uint256 amount0, uint256 amount1) {
    if (sqrtRatioAX96 > sqrtRatioBX96) (sqrtRatioAX96, sqrtRatioBX96) = (sqrtRatioBX96, sqrtRatioAX96);

    if (sqrtRatioX96 <= sqrtRatioAX96) {
      amount0 = getAmount0ForLiquidity(sqrtRatioAX96, sqrtRatioBX96, liquidity);
    } else if (sqrtRatioX96 < sqrtRatioBX96) {
      amount0 = getAmount0ForLiquidity(sqrtRatioX96, sqrtRatioBX96, liquidity);
      amount1 = getAmount1ForLiquidity(sqrtRatioAX96, sqrtRatioX96, liquidity);
    } else {
      amount1 = getAmount1ForLiquidity(sqrtRatioAX96, sqrtRatioBX96, liquidity);
    }
  }
}
