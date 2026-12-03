// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {HookstreamCurveHook} from "src/HookstreamCurveHook.sol";
import {CurvePoolStorage as S} from "src/libraries/CurvePoolStorage.sol";
import {DemoSplitRouter} from "./DemoSplitRouter.sol";
import {DemoOpenKeeper} from "./DemoOpenKeeper.sol";

interface IOpenMintToken {
    function mint(address to, uint256 amount) external;
}

/// @notice Testnet try-it path: one transaction for a visitor who holds nothing but gas.
/// It re-arms each maker's lapsed quote through the open demo keeper, mints the test tokens
/// the order pays with, sends the order through the hook as one split swap, and hands the
/// visitor what the makers paid out.
/// @dev Demo and test use only. It works only with test tokens that have an open `mint` and
/// pools whose keeper is the `DemoOpenKeeper`. The swap itself is `DemoSplitRouter.swapSplit`,
/// unchanged: the same unlock, the same hook quotes and limits.
contract DemoTryItRouter is DemoSplitRouter {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;

    DemoOpenKeeper public immutable keeper;

    event Tried(
        address indexed visitor, bool zeroForOne, bool exactInput, uint256 paid, uint256 received
    );

    constructor(IPoolManager manager, DemoOpenKeeper keeper_) DemoSplitRouter(manager) {
        keeper = keeper_;
    }

    /// @notice What each part would be quoted once its pool is re-armed. Not a view: call it
    /// with eth_call. The re-arm happens inside the simulation and is thrown away.
    /// @return quoted Per part: the output if `exactInput`, else the input.
    function preview(Part[] calldata parts, bool zeroForOne, bool exactInput)
        external
        returns (uint256[] memory quoted)
    {
        HookstreamCurveHook hook = keeper.hook();
        quoted = new uint256[](parts.length);
        for (uint256 i; i < parts.length; ++i) {
            bytes32 id = PoolId.unwrap(parts[i].key.toId());
            keeper.refresh(id);
            S.Quote memory q = hook.quote(id, address(this), zeroForOne, exactInput, parts[i].amount);
            quoted[i] = exactInput ? q.takerOut : q.takerIn;
        }
    }

    /// @notice Re-arm, mint the input, swap every part, pay the caller the output.
    /// @param parts As in `swapSplit`: each part's amount and its own limit.
    /// @return paid Test tokens minted and spent. @return received Output sent to the caller.
    function tryIt(Part[] calldata parts, bool zeroForOne, bool exactInput)
        external
        returns (uint256 paid, uint256 received)
    {
        uint256 n = parts.length;
        if (n == 0) revert NoParts();
        uint256 budget;
        for (uint256 i; i < n; ++i) {
            keeper.refresh(PoolId.unwrap(parts[i].key.toId()));
            budget += exactInput ? parts[i].amount : parts[i].limit;
        }
        IERC20 tokenIn =
            IERC20(Currency.unwrap(zeroForOne ? parts[0].key.currency0 : parts[0].key.currency1));
        IERC20 tokenOut =
            IERC20(Currency.unwrap(zeroForOne ? parts[0].key.currency1 : parts[0].key.currency0));
        IOpenMintToken(address(tokenIn)).mint(address(this), budget);
        uint256 inBefore = tokenIn.balanceOf(address(this));
        uint256 outBefore = tokenOut.balanceOf(address(this));
        // swapSplit pays from its caller with transferFrom; here the caller is this contract.
        tokenIn.forceApprove(address(this), budget);
        this.swapSplit(parts, zeroForOne, exactInput);
        paid = inBefore - tokenIn.balanceOf(address(this));
        received = tokenOut.balanceOf(address(this)) - outBefore;
        tokenOut.safeTransfer(msg.sender, received);
        emit Tried(msg.sender, zeroForOne, exactInput, paid, received);
    }
}
