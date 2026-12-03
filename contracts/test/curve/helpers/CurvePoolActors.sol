// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {Currency} from "v4-core/types/Currency.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {BalanceDelta, BalanceDeltaLibrary} from "v4-core/types/BalanceDelta.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {MockERC20Decimals} from "test/mocks/MockERC20Decimals.sol";

/// @dev Mints backed claims directly to the hook without using pool funding.
contract CurvePoolClaimsDonor is IUnlockCallback {
    IPoolManager private immutable _manager;

    constructor(IPoolManager manager_) {
        _manager = manager_;
    }

    function donate(address token, address receiver, uint256 amount) external {
        _manager.unlock(abi.encode(token, receiver, amount));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(_manager));
        (address token, address receiver, uint256 amount) =
            abi.decode(data, (address, address, uint256));
        Currency currency = Currency.wrap(token);
        _manager.sync(currency);
        require(IERC20(token).transfer(address(_manager), amount));
        _manager.settle();
        _manager.mint(receiver, uint256(uint160(token)), amount);
        return "";
    }
}

/// @dev Can be a legitimate maker of pool B while its transfer funds pool A.
contract CurvePoolReentrantToken is MockERC20Decimals {
    address public target;
    bytes public payload;
    bool public armed;
    bool public attempted;
    bool public succeeded;
    bytes public failure;

    constructor() MockERC20Decimals("Callback token", "CALL", 6) {}

    function arm(address target_, bytes calldata payload_) external {
        target = target_;
        payload = payload_;
        armed = true;
        attempted = false;
        succeeded = false;
    }

    function transferFrom(address from, address to, uint256 amount) public override returns (bool) {
        bool ok = super.transferFrom(from, to, amount);
        if (armed && msg.sender == target) {
            armed = false;
            attempted = true;
            (succeeded, failure) = target.call(payload);
        }
        return ok;
    }
}

/// @dev Real pinned PoolManager settlement; official periphery is proved on the fork.
contract CurvePoolSwapRouter is IUnlockCallback {
    using BalanceDeltaLibrary for BalanceDelta;
    IPoolManager private immutable _manager;
    bool private _entered;

    constructor(IPoolManager manager_) {
        _manager = manager_;
    }

    function swap(
        PoolKey calldata key,
        bool zeroForOne,
        bool exactInput,
        uint128 amount,
        uint128 limit
    ) external {
        require(!_entered, "router reentry");
        _entered = true;
        _manager.unlock(abi.encode(msg.sender, key, zeroForOne, exactInput, amount, limit));
        _entered = false;
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(_manager) && _entered, "invalid callback");
        (
            address payer,
            PoolKey memory key,
            bool zeroForOne,
            bool exactInput,
            uint128 amount,
            uint128 limit
        ) = abi.decode(data, (address, PoolKey, bool, bool, uint128, uint128));
        BalanceDelta delta = _manager.swap(
            key,
            SwapParams(
                zeroForOne,
                exactInput ? -int256(uint256(amount)) : int256(uint256(amount)),
                zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1
            ),
            ""
        );
        int256 d0 = delta.amount0();
        int256 d1 = delta.amount1();
        uint256 input = uint256(-(zeroForOne ? d0 : d1));
        uint256 output = uint256(zeroForOne ? d1 : d0);
        require(exactInput ? output >= limit : input <= limit, "slippage");
        require(exactInput ? input == amount : output == amount, "specified leg");
        if (d0 < 0) _settle(key.currency0, payer, uint256(-d0));
        if (d1 < 0) _settle(key.currency1, payer, uint256(-d1));
        if (d0 > 0) _manager.take(key.currency0, payer, uint256(d0));
        if (d1 > 0) _manager.take(key.currency1, payer, uint256(d1));
        return abi.encode(delta);
    }

    function _settle(Currency currency, address payer, uint256 amount) private {
        _manager.sync(currency);
        require(IERC20(Currency.unwrap(currency)).transferFrom(payer, address(_manager), amount));
        _manager.settle();
    }
}

contract CurvePoolOutsideLP is IUnlockCallback {
    IPoolManager private immutable _manager;

    constructor(IPoolManager manager_) {
        _manager = manager_;
    }

    function add(PoolKey memory key) external {
        _manager.unlock(abi.encode(key));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(_manager));
        _manager.modifyLiquidity(
            abi.decode(data, (PoolKey)),
            ModifyLiquidityParams(-120, 120, 1000, bytes32(0)),
            ""
        );
        return "";
    }
}
