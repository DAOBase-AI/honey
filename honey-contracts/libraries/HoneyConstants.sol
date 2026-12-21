// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @title HoneyConstants
/// @notice Frozen protocol ratios and timing parameters from HNY-SRS-V2 §3.
/// @dev All percentages use basis points (BPS = 10_000). USD amounts use 18 decimals on-chain.
library HoneyConstants {
  /// @dev Matches on-chain oracle USD precision (1e18).
  uint256 internal constant USD_DECIMALS = 18;
  uint256 internal constant BPS = 10_000;

  // --- Contribute BNB routing (every deposit) ---
  uint256 internal constant BNB_BUY_BPS = 7000; // 70% → Pancake BEE buy
  uint256 internal constant BNB_INSURANCE_BPS = 3000; // 30% → insurance vault

  // --- Purchased BEE split (60 + 5 + 5 = 70 parts) ---
  uint256 internal constant BEE_LP_BPS = 6000;
  uint256 internal constant BEE_STAKE_BPS = 500;
  uint256 internal constant BEE_JELLY_BPS = 500;

  // --- BEE Bank pull per contribute (ops treasury, separate from user BNB path) ---
  uint256 internal constant BEE_BANK_PULL_BPS = 3000; // 30% of deposit USD-equiv
  /// @dev HIP-44: skip BeeBank buyback when capped pull is below this (0.001 BEE).
  ///      Dust inventory / monthly remainder stays for a later contribute.
  uint256 internal constant MIN_BANK_PULL = 1e15;

  // --- Reserve daily release: R = min(lpHoney × 2%, reserveBalance × 3%) ---
  uint256 internal constant RESERVE_LP_RELEASE_BPS = 200; // 2% of HONEY in HONEY/BEE LP
  uint256 internal constant RESERVE_BALANCE_RELEASE_BPS = 300; // 3% of CTR-006 balance

  // --- HONEY withdraw fee (enforced in HoneyIncomePool) ---
  uint256 internal constant HONEY_WITHDRAW_FEE_BPS = 2000; // 20% gross
  uint256 internal constant HONEY_FEE_JELLY_BPS = 1000; // half of fee → jelly pool
  uint256 internal constant HONEY_FEE_OPS_BPS = 1000; // half of fee → ops wallet

  // --- Position / insurance ---
  uint256 internal constant HIVE_ENERGY_MULTIPLIER = 3; // energy += depositUsd × 3
  /// @dev Active-position income withdraw USD cap (excl. system grants): ≤ principal × this.
  uint256 internal constant POSITION_WITHDRAW_USD_MULTIPLIER = 3;
  uint256 internal constant INSURANCE_PERIOD = 180 days; // from policyEffectivity (first contribute)
  uint256 internal constant INSURANCE_EXECUTE_DELAY = 48 hours; // cancel window; then request is final
  uint256 internal constant INCOME_RELEASE_DELAY = 24 hours; // off-chain pending_income anchor

  // --- Royal Jelly (on-chain 1% daily release to IncomePool; BAT-004 credits leaders) ---
  uint256 internal constant ROYAL_JELLY_DAILY_RATE_BPS = 100; // 1% of pool BEE/HONEY balance / day

  // --- Staking (on-chain 1% daily release of reward float to IncomePool; BAT-004 credits) ---
  uint256 internal constant STAKING_DAILY_RATE_BPS = 100; // 1% of (balance − principal) / day

  uint256 internal constant MIN_CONTRIBUTE_USD = 100 ether;

  // --- Contribute Scheme B (deposit price protection) ---
  /// @dev Max BEE shortfall vs 24h TWAP expectation before contribute reverts (10%).
  uint256 internal constant CONTRIBUTE_BEE_ABORT_BPS = 1000;
  /// @dev Grace band on BEE shortfall before cutting credited principal (1% — covers V3 fee tier).
  uint256 internal constant CONTRIBUTE_BEE_GRACE_BPS = 100;
  /// @dev HONEY legs when buying disabled: minOut = pre-trade getAmountOut × (100% − this).
  uint256 internal constant CONTRIBUTE_HONEY_RESERVE_SLIPPAGE_BPS = 1000; // → 90% of quote
  /// @dev HONEY legs when buying enabled: oracle floor haircut (5%).
  uint256 internal constant CONTRIBUTE_HONEY_ORACLE_SLIPPAGE_BPS = 500;

  /// @dev Legacy alias — prefer Scheme B constants above.
  uint256 internal constant CONTRIBUTE_SLIPPAGE_BPS = CONTRIBUTE_HONEY_ORACLE_SLIPPAGE_BPS;

  // --- IncomePool daily HONEY withdraw cap (HIP-29 / HIP-40) ---
  /// @dev Cap base = max Reserve release over this many GMT+8 days (inclusive of today).
  uint256 internal constant DAILY_CAP_RELEASE_LOOKBACK_DAYS = 7;
  /// @dev Hard ceiling on `dailyCapMultiplier` (ops may decrease immediately; increases via Timelock admin).
  uint256 internal constant MAX_DAILY_CAP_MULTIPLIER = 10;
}
