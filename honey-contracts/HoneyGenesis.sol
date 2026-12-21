// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {HoneyToken} from "./HoneyToken.sol";
import {IPancakeRouter02, IPancakeFactory} from "./interfaces/IPancakeRouter02.sol";
import {IPancakePair} from "./interfaces/IPancakePair.sol";

/// @title HoneyGenesis
/// @notice Atomic genesis: get/create HONEY/BEE pair → setPair → transfer+mint LP to 0xdead →
///         fund Reserve with 975M HONEY → transfer HoneyToken ownership → self-renounce.
/// @dev Pool seeds 25M HONEY + `beeAmount` BEE at 1:1 genesis price; remainder of 1B supply → Reserve.
/// @dev Deploy order:
///        1. Deploy HoneyToken (holder = deployer) + Reserve + this contract, OR
///        2. Deploy HoneyToken(initialHolder = this) so this holds 1B + owns the token,
///           then call `run` after funding BEE.
///      Prefer deploying HoneyToken and calling `run` in adjacent blocks so the pair
///      address is not front-runnable for long. Even if front-run, `getPair` + direct
///      `mint` tolerates a pre-created / dust-seeded pair.
///      Oracle must be deployed **after** `run` (needs the real pair) — 24h warmup starts then.
contract HoneyGenesis is Ownable {
  using SafeERC20 for IERC20;

  address public constant LP_BURN = 0x000000000000000000000000000000000000dEaD;
  uint256 public constant POOL_HONEY = 25_000_000 ether; // 25M
  uint256 public constant RESERVE_HONEY = 975_000_000 ether; // 975M

  HoneyToken public immutable honey;
  IERC20 public immutable bee;
  IPancakeRouter02 public immutable router;
  address public immutable reserve;
  address public immutable finalTokenOwner;

  bool public executed;
  address public pair;

  event GenesisExecuted(
    address indexed pair,
    address indexed reserve,
    uint256 poolHoney,
    uint256 poolBee,
    uint256 reserveHoney,
    address indexed tokenOwner
  );
  event Rescued(address indexed token, address indexed to, uint256 amount);

  error AlreadyExecuted();
  error InvalidAddress();
  error InsufficientBee();
  error InsufficientHoney();
  error PairCreateFailed();
  error NotTokenOwner();

  /// @param honey_ HoneyToken (this contract should be initialHolder + owner).
  /// @param bee_ BEE token (fund this contract with `beeAmount` before `run`).
  /// @param router_ Pancake V2 router (used only for `factory()`).
  /// @param reserve_ HoneyReserve receiving 975M HONEY.
  /// @param finalTokenOwner_ Receives HoneyToken ownership (typically 48h Timelock).
  constructor(
    address honey_,
    address bee_,
    address router_,
    address reserve_,
    address finalTokenOwner_
  ) Ownable(msg.sender) {
    if (
      honey_ == address(0) || bee_ == address(0) || router_ == address(0)
        || reserve_ == address(0) || finalTokenOwner_ == address(0)
    ) {
      revert InvalidAddress();
    }
    honey = HoneyToken(honey_);
    bee = IERC20(bee_);
    router = IPancakeRouter02(router_);
    reserve = reserve_;
    finalTokenOwner = finalTokenOwner_;
  }

  /// @notice Rescue tokens before `run` if genesis cannot complete (owner only).
  function rescue(address token, address to, uint256 amount) external onlyOwner {
    if (executed) revert AlreadyExecuted();
    if (to == address(0)) revert InvalidAddress();
    IERC20(token).safeTransfer(to, amount);
    emit Rescued(token, to, amount);
  }

  /// @notice One-shot genesis. Requires this contract to own HoneyToken and hold full supply + BEE.
  /// @param beeAmount BEE to pair with 25M HONEY in the official pool (genesis 1 HONEY = 1 BEE → pass 25M).
  function run(uint256 beeAmount) external onlyOwner {
    if (executed) revert AlreadyExecuted();
    if (honey.owner() != address(this)) revert NotTokenOwner();
    if (beeAmount == 0) revert InsufficientBee();
    if (bee.balanceOf(address(this)) < beeAmount) revert InsufficientBee();
    if (honey.balanceOf(address(this)) < POOL_HONEY + RESERVE_HONEY) {
      revert InsufficientHoney();
    }

    address owner_ = owner();
    executed = true;

    IPancakeFactory factory = IPancakeFactory(router.factory());
    // Prefer getPair first — createPair reverts with PAIR_EXISTS if already created.
    address created = factory.getPair(address(honey), address(bee));
    if (created == address(0)) {
      created = factory.createPair(address(honey), address(bee));
    }
    if (created == address(0)) revert PairCreateFailed();
    pair = created;

    // Set buy gate onto the real pair before liquidity exists (blocks MEV buy race).
    honey.setPair(created);

    // Direct transfer + mint: first mint uses (balance − reserve), so dust BEE an
    // attacker pre-seeded (and synced) is donated to the pool instead of reverting.
    IERC20(address(honey)).safeTransfer(created, POOL_HONEY);
    bee.safeTransfer(created, beeAmount);
    IPancakePair(created).mint(LP_BURN);

    IERC20(address(honey)).safeTransfer(reserve, RESERVE_HONEY);

    // Return any leftover BEE (over-funded Genesis) to the deployer/owner.
    uint256 leftoverBee = bee.balanceOf(address(this));
    if (leftoverBee > 0) {
      bee.safeTransfer(owner_, leftoverBee);
    }

    honey.transferOwnership(finalTokenOwner);
    emit GenesisExecuted(created, reserve, POOL_HONEY, beeAmount, RESERVE_HONEY, finalTokenOwner);

    renounceOwnership();
  }
}
