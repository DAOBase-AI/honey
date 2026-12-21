// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface AutomationCompatibleInterface {
    /**
     * @notice method that is simulated by the keepers to see if any work actually
     * needs to be performed. This method does does not actually need to be
     * executable, and since it is only ever simulated it can consume lots of gas.
     * @dev To ensure that it is never called, you may want to add the
     * cannotExecute modifier from KeeperBase to your implementation of this method.
     * @param checkData specified in the upkeep registration so it is always the
     * same for a registered upkeep. This can easily be broken down into specific
     * arguments using `abi.decode`, and can also be structured like a tuple so
     * that decoding into multiple arguments is possible.
     * @return upkeepNeeded boolean to indicate whether the keeper should call
     * performUpkeep or not.
     * @return performData bytes that the keeper should call performUpkeep with, if
     * upkeep is needed. If you would like to encode data to decode later, try
     * `abi.encode`.
     */
    function checkUpkeep(
        bytes calldata checkData
    ) external returns (bool upkeepNeeded, bytes memory performData);

    /**
     * @notice method that is actually executed by the keepers. The data returned
     * by the checkUpkeep simulation will be passed into this method to actually be
     * executed.
     * @dev The input to this method should not be trusted, and the caller should be
     * verified by some authorization mechanism, e.g. onlyCallableByKeeper or
     * via forwarded call from the registry.
     * @param performData the data returned by the checkUpkeep simulation. Usually
     * this is only used if the checkUpkeep method needs to pass some computed
     * data to performUpkeep, otherwise this parameter can safely be ignored.
     */
    function performUpkeep(bytes calldata performData) external;
}
