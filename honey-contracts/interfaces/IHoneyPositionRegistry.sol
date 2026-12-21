// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title IHoneyPositionRegistry
/// @notice On-chain position, insurance, and income-withdrawal tracking (CTR-014).
/// @dev `accruedValueUsd` is synced from off-chain settlement (BAT-010) for split-hive.
///      Insurance uses first-deposit `insuredAmount` / `insuredValue` / `insuredTotal`
///      and lifetime `withdrawnUsd` from CTR-015. Income release timing lives in the DB.
///      Cap-counted cash-out is limited to `3 ×` lifetime deposits (`addressDepositedUsd`),
///      excluding uncapped sources (system-account grants and staking-pool BEE rewards).
///      Hive energy / split-hive accrual remain round-scoped and are unaffected.
interface IHoneyPositionRegistry {
  /// @notice Per-wallet position snapshot used by Contribute, Insurance, IncomePool, and Staking.
  struct Position {
    uint256 positionId; // increments when a new round opens after split-hive
    uint256 totalPrincipalUsd; // cumulative USD contributed in the active round (18 decimals)
    uint256 hiveEnergy; // weight for passive income; zeroed on split-hive / insurance exit
    uint256 exitBaseUsd; // split-hive threshold base (= totalPrincipal in V2)
    uint256 accruedValueUsd; // booked USD toward 3× exit (BAT-004 sync); not used for insurance
    bool positionOpen;
    bool splitHiveApplied;
    // --- Insurance (first contribute only) ---
    uint256 insuredAmount; // 30% BNB slice of first contribute (wei)
    uint256 insuredValue; // USD of that 30% BNB at first contribute
    uint256 insuredTotal; // USD of the first contribute
    uint256 policyEffectivity; // first-contribute timestamp; 180-day clock
    bool insuranceActive;
    bool insuranceClaimed; // BNB payout taken
    bool insuranceFinalized; // 48h elapsed without cancel; income/contribute/stake dead
    bool permanentlyBanned; // set on finalize; blocks CTR-004 and CTR-012
    uint256 insuranceRequestAt; // 0 = no pending/final request
    uint256 withdrawnUsd; // lifetime cap-counted USD via CTR-015 (insurance; excludes uncapped sources)
    /// @dev Lifetime cap-counted USD withdrawn toward `3 × addressDepositedUsd`.
    ///      Not reset when a new round opens after split-hive / force-exit.
    uint256 positionWithdrawnUsdTowardCap;
  }

  function getPosition(address user) external view returns (Position memory);

  function permanentlyBanned(address user) external view returns (bool);

  /// @notice True when a request is pending or the address is already banned.
  function isContributeLocked(address user) external view returns (bool);

  /// @notice True when the 48h cancel window has elapsed (derived or persisted).
  function isInsuranceFinal(address user) external view returns (bool);

  /// @notice True when income withdraw must revert (insurance request is final).
  function isIncomeWithdrawLocked(address user) external view returns (bool);

  /// @notice Remaining USD room under the lifetime 3× deposit withdraw cap.
  function remainingPositionWithdrawCap(address user) external view returns (uint256);

  /// @notice Params for `recordContribute` (wraps ≥5 args to avoid stack-too-deep).
  /// @dev `depositUsd` = credited principal (Scheme B). `paidUsd` = Chainlink USD of msg.value.
  struct RecordContributeParams {
    address user;
    uint256 depositUsd;
    uint256 paidUsd;
    uint256 insuranceBnb;
    uint256 insuranceUsd;
    bool isFirstDeposit;
  }

  /// @notice Called by CTR-004 after a successful contribute.
  function recordContribute(RecordContributeParams calldata p)
    external
    returns (uint256 positionId);

  /// @notice BAT-010 keeper sync of booked earnings USD (split-hive only).
  /// @param expectedPositionId Must match the member's current round (HIP-21).
  function syncAccruedValue(address user, uint256 expectedPositionId, uint256 accruedValueUsd)
    external;

  /// @notice BAT-010 applies 3× split-hive closure on-chain.
  /// @param expectedPositionId Must match the member's current open round (HIP-21).
  function applySplitHive(address user, uint256 expectedPositionId) external;

  /// @notice CTR-008 starts the 48h insurance cancel window.
  function beginInsuranceRequest(address user) external;

  /// @notice CTR-008 cancels a pending insurance request (within 48h).
  function cancelInsuranceRequest(address user) external;

  /// @notice CTR-008 persists automatic finalization after 48h without cancel.
  function finalizeInsuranceRequest(address user) external;

  /// @notice CTR-008 records BNB payout taken.
  function applyInsuranceClaim(address user) external;

  /// @notice CTR-008 clears the reserved first-deposit insurance BNB after surplus forward.
  /// @dev Called when `withdrawnUsd >= insuredTotal` and vault forwards `insuredAmount` out.
  function applyInsuranceSurplusRelease(address user) external;

  /// @notice CTR-015 reports oracle-priced USD withdrawn.
  /// @param usdAmount Total oracle USD of this withdraw.
  /// @param uncappedUsd Portion excluded from both insurance `withdrawnUsd` and the 3× position cap
  ///        (system grants and/or staking BEE). Only `usdAmount − uncappedUsd` is recorded.
  function recordIncomeWithdrawal(address user, uint256 usdAmount, uint256 uncappedUsd) external;

  /// @notice Admin/keeper forced position close without insurance payout.
  /// @param expectedPositionId Must match the member's current round (HIP-21).
  function forceExit(address user, uint256 expectedPositionId) external;
}
