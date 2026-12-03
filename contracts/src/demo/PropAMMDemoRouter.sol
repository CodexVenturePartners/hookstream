// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "@uniswap/v4-core/src/interfaces/IPoolManager.sol";
import {PoolKey} from "@uniswap/v4-core/src/types/PoolKey.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {V4Router} from "v4-periphery/src/V4Router.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {ReentrancyLock} from "v4-periphery/src/base/ReentrancyLock.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";

/// @notice Local-demo adapter using real V4Router action dispatch and slippage checks.
/// @dev Demo and test use only; not a shared mainnet router. It has no deadline: callers
/// that need one should use Uniswap's Universal Router.
contract PropAMMDemoRouter is V4Router, ReentrancyLock {
    using SafeERC20 for IERC20;

    error ManagerHasNoCode();
    error ZeroAmount();

    constructor(IPoolManager manager) V4Router(manager) {
        if (address(manager).code.length == 0) revert ManagerHasNoCode();
    }

    function swap(
        PoolKey calldata key,
        bool zeroForOne,
        bool exactInput,
        uint128 amount,
        uint128 limit
    ) external isNotLocked {
        // V4Router reads 0 as OPEN_DELTA; a demo swap always names its amount.
        if (amount == 0) revert ZeroAmount();
        bytes[] memory params = new bytes[](3);
        if (exactInput) {
            params[0] =
                abi.encode(IV4Router.ExactInputSingleParams(key, zeroForOne, amount, limit, ""));
        } else {
            params[0] =
                abi.encode(IV4Router.ExactOutputSingleParams(key, zeroForOne, amount, limit, ""));
        }
        params[1] = abi.encode(
            zeroForOne ? key.currency0 : key.currency1,
            exactInput ? uint256(amount) : uint256(limit)
        );
        params[2] = abi.encode(
            zeroForOne ? key.currency1 : key.currency0,
            exactInput ? uint256(limit) : uint256(amount)
        );
        // Same unlock boundary as BaseActionsRouter; this wrapper constructs memory data.
        poolManager.unlock(
            abi.encode(
                abi.encodePacked(
                    uint8(
                        exactInput ? Actions.SWAP_EXACT_IN_SINGLE : Actions.SWAP_EXACT_OUT_SINGLE
                    ),
                    uint8(Actions.SETTLE_ALL),
                    uint8(Actions.TAKE_ALL)
                ),
                params
            )
        );
    }

    function _pay(Currency currency, address payer, uint256 amount) internal override {
        IERC20(Currency.unwrap(currency)).safeTransferFrom(payer, address(poolManager), amount);
    }

    function msgSender() public view override returns (address) {
        return _getLocker();
    }
}
