// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {IV4Router} from "v4-periphery/src/interfaces/IV4Router.sol";
import {Actions} from "v4-periphery/src/libraries/Actions.sol";
import {PropAMMDemoRouter} from "src/demo/PropAMMDemoRouter.sol";

/// @notice The demo router plus one call that sends an order to several makers' pools in one
/// transaction: one unlock, one swap per pool, the input paid once and the output taken once.
/// @dev Demo and test use only. It is the same V4Router plan Uniswap's Universal Router runs
/// for a split route (a swap action per pool, then SETTLE_ALL and TAKE_ALL). Choosing the split
/// is the caller's job; this contract only executes it.
contract DemoSplitRouter is PropAMMDemoRouter {
    /// @param amount The part's specified amount: input if `exactInput`, else output.
    /// @param limit The part's own slippage limit: minimum output if `exactInput`, else
    /// maximum input.
    struct Part {
        PoolKey key;
        uint128 amount;
        uint128 limit;
    }

    error NoParts();
    error DifferentPair();

    constructor(IPoolManager manager) PropAMMDemoRouter(manager) {}

    /// @notice Swap every part in one transaction. All parts trade the same pair in the same
    /// direction and mode. Any part missing its limit reverts the whole order.
    function swapSplit(Part[] calldata parts, bool zeroForOne, bool exactInput)
        external
        isNotLocked
    {
        uint256 n = parts.length;
        if (n == 0) revert NoParts();
        Currency currency0 = parts[0].key.currency0;
        Currency currency1 = parts[0].key.currency1;
        bytes memory actions = new bytes(n + 2);
        bytes[] memory params = new bytes[](n + 2);
        bytes1 swapAction = bytes1(
            uint8(exactInput ? Actions.SWAP_EXACT_IN_SINGLE : Actions.SWAP_EXACT_OUT_SINGLE)
        );
        uint256 amounts;
        uint256 limits;
        for (uint256 i; i < n; ++i) {
            Part calldata part = parts[i];
            // V4Router reads 0 as OPEN_DELTA; a demo swap always names its amount.
            if (part.amount == 0) revert ZeroAmount();
            if (!(part.key.currency0 == currency0) || !(part.key.currency1 == currency1)) {
                revert DifferentPair();
            }
            actions[i] = swapAction;
            params[i] = exactInput
                ? abi.encode(
                    IV4Router.ExactInputSingleParams(
                        part.key, zeroForOne, part.amount, part.limit, ""
                    )
                )
                : abi.encode(
                    IV4Router.ExactOutputSingleParams(
                        part.key, zeroForOne, part.amount, part.limit, ""
                    )
                );
            amounts += part.amount;
            limits += part.limit;
        }
        actions[n] = bytes1(uint8(Actions.SETTLE_ALL));
        actions[n + 1] = bytes1(uint8(Actions.TAKE_ALL));
        // Pay at most the summed input; receive at least the summed output.
        params[n] = abi.encode(zeroForOne ? currency0 : currency1, exactInput ? amounts : limits);
        params[n + 1] =
            abi.encode(zeroForOne ? currency1 : currency0, exactInput ? limits : amounts);
        poolManager.unlock(abi.encode(actions, params));
    }
}
