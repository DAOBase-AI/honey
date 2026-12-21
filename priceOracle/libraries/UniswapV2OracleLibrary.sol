// SPDX-License-Identifier: GPL-3.0-or-later
pragma solidity ^0.8.24;

import {IPancakePair} from "../interfaces/IPancakePair.sol";
import {FixedPoint} from "./FixedPoint.sol";

/// @notice Uniswap V2 oracle helper — counterfactual cumulative prices at the current block
library UniswapV2OracleLibrary {
    using FixedPoint for *;

    function currentBlockTimestamp() internal view returns (uint32) {
        return uint32(block.timestamp % 2 ** 32);
    }

    /// @notice Produces the cumulative price using counterfactuals to save gas and avoid a call to sync.
    function currentCumulativePrices(
        address pair
    )
        internal
        view
        returns (
            uint256 price0Cumulative,
            uint256 price1Cumulative,
            uint32 blockTimestamp
        )
    {
        blockTimestamp = currentBlockTimestamp();
        price0Cumulative = IPancakePair(pair).price0CumulativeLast();
        price1Cumulative = IPancakePair(pair).price1CumulativeLast();

        (
            uint112 reserve0,
            uint112 reserve1,
            uint32 blockTimestampLast
        ) = IPancakePair(pair).getReserves();
        if (blockTimestampLast != blockTimestamp) {
            uint32 timeElapsed;
            unchecked {
                timeElapsed = blockTimestamp - blockTimestampLast;
            }
            price0Cumulative +=
                uint256(FixedPoint.encode(reserve1).uqdiv(reserve0)._x) *
                timeElapsed;
            price1Cumulative +=
                uint256(FixedPoint.encode(reserve0).uqdiv(reserve1)._x) *
                timeElapsed;
        }
    }
}
