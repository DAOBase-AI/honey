// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface IPancakeV3Pool {
    function token0() external view returns (address);

    function token1() external view returns (address);

    function observe(
        uint32[] calldata secondsAgos
    )
        external
        view
        returns (
            int56[] memory tickCumulatives,
            uint160[] memory secondsPerLiquidityCumulativeX128s
        );

    function increaseObservationCardinalityNext(
        uint16 observationCardinalityNext
    ) external;

    function slot0()
        external
        view
        returns (
            uint160 sqrtPriceX96,
            int24 tick,
            uint16 observationIndex,
            uint16 observationCardinality,
            uint16 observationCardinalityNext,
            uint32 feeProtocol,
            bool unlocked
        );
}
