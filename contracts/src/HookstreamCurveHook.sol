// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {
    IERC20Metadata
} from "openzeppelin-contracts/contracts/token/ERC20/extensions/IERC20Metadata.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Math} from "openzeppelin-contracts/contracts/utils/math/Math.sol";
import {IHooks} from "v4-core/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/interfaces/IPoolManager.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/types/PoolOperation.sol";
import {IUnlockCallback} from "v4-core/interfaces/callback/IUnlockCallback.sol";
import {Hooks} from "v4-core/libraries/Hooks.sol";
import {StateLibrary} from "v4-core/libraries/StateLibrary.sol";
import {ProtocolFeeLibrary} from "v4-core/libraries/ProtocolFeeLibrary.sol";
import {TickMath} from "v4-core/libraries/TickMath.sol";
import {PoolKey} from "v4-core/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/types/Currency.sol";
import {BeforeSwapDelta, toBeforeSwapDelta} from "v4-core/types/BeforeSwapDelta.sol";
import {BalanceDelta} from "v4-core/types/BalanceDelta.sol";
import {HookstreamCurveMathEngine} from "./HookstreamCurveMathEngine.sol";
import {CurveTypes} from "./libraries/CurveTypes.sol";
import {CurveControls} from "./libraries/CurveControls.sol";
import {CurveRecovery} from "./libraries/CurveRecovery.sol";
import {CurvePoolStorage as CPS} from "./libraries/CurvePoolStorage.sol";
import {
    HookstreamParametricCurveMath as CurveMath
} from "./libraries/HookstreamParametricCurveMath.sol";

/// @notice One immutable hook, permissionless maker-owned pools and isolated inventory.
/// @dev Standard non-rebasing/non-fee-on-transfer ERC20s only. No hook administrator.
contract HookstreamCurveHook is IUnlockCallback {
    using SafeERC20 for IERC20;
    using PoolIdLibrary for PoolKey;
    using CurrencyLibrary for Currency;
    using StateLibrary for IPoolManager;
    using ProtocolFeeLibrary for uint24;

    uint256 private constant PPM = 1_000_000;
    uint256 private constant MAX_AMOUNT = uint256(uint128(type(int128).max));
    IPoolManager public immutable poolManager;
    HookstreamCurveMathEngine public immutable mathEngine;
    mapping(bytes32 => CPS.Pool) private _pools;
    mapping(address => uint256) public aggregateLiability;
    mapping(bytes32 => mapping(address => CPS.Discount)) private _discounts;
    bool private _locked;
    bytes32 private _pendingUnlock;

    error Unauthorized();
    error UnknownPool();
    error InvalidPool();
    error PoolAlreadyRegistered();
    error OutsideLiquidity();
    error UnsupportedCallback();
    error InvalidRisk();
    error InvalidAmount();
    error InvalidPositionIntent();
    error InvalidEnvelope();
    error InvalidNonce();
    error StateChanged();
    error InventoryOutsideGuard();
    error ModelDomainExhausted();
    error NotReady();
    error Paused();
    error StaleModel();
    error InsufficientBacking();
    error ClaimsDeficit();
    error TradeCap();
    error VolumeCap();
    error BaseVolumeCap();
    error InvalidFee();
    error InvalidFeeCollector();
    error InvalidDiscount();
    error ReentrantCall();
    error InvalidUnlock();
    error HookDataNotEmpty();
    error UnsupportedPriceLimit();
    error NumericEnvelope();

    event PoolCreated(
        bytes32 indexed poolId,
        address indexed maker,
        address currency0,
        address currency1,
        uint24 keyFee,
        int24 tickSpacing,
        bool baseIsCurrency0
    );
    event InventoryChanged(
        bytes32 indexed poolId, address indexed maker, bool funded, uint128 amount0, uint128 amount1
    );
    event KeeperUpdated(bytes32 indexed poolId, address keeper);
    event GuardianUpdated(bytes32 indexed poolId, address guardian);
    event RiskConfigured(bytes32 indexed poolId, bytes32 configHash, uint64 controlEpoch);
    event PoolPaused(bytes32 indexed poolId, bool paused, uint64 controlEpoch);
    event ModelPublished(
        bytes32 indexed poolId,
        uint64 nonce,
        uint64 modelVersion,
        uint64 controlEpoch,
        bytes32 publicationHash
    );
    event ReferenceUpdated(
        bytes32 indexed poolId,
        uint64 nonce,
        uint64 modelVersion,
        uint64 controlEpoch,
        bytes32 publicationHash
    );
    event ModelCancelled(bytes32 indexed poolId, uint64 nonce, uint64 controlEpoch);
    event CallerDiscountUpdated(
        bytes32 indexed poolId, address indexed caller, uint32 discountPpm, uint64 discountEpoch
    );
    event HookSwap(
        bytes32 indexed poolId, address indexed sender, int256 amount0, int256 amount1, uint24 fee
    );
    event CurveFill(
        bytes32 indexed poolId,
        uint64 nonce,
        uint64 fillSequence,
        uint256 baseAmount,
        int128 positionAfter,
        address feeCurrency,
        uint256 protocolFee,
        address collector
    );

    modifier nonReentrant() {
        if (_locked) revert ReentrantCall();
        _locked = true;
        _;
        _locked = false;
    }
    modifier onlyManager() {
        if (msg.sender != address(poolManager)) revert Unauthorized();
        _;
    }

    constructor(IPoolManager manager) {
        if (address(manager).code.length == 0) revert InvalidPool();
        poolManager = manager;
        mathEngine = new HookstreamCurveMathEngine();
        Hooks.Permissions memory permissions;
        permissions.beforeInitialize = true;
        permissions.beforeAddLiquidity = true;
        permissions.beforeSwap = true;
        permissions.beforeSwapReturnDelta = true;
        Hooks.validateHookPermissions(IHooks(address(this)), permissions);
    }

    function createPool(PoolKey calldata key, bool baseIsCurrency0, uint160 sqrtPriceX96)
        external
        nonReentrant
        returns (bytes32 id)
    {
        address token0 = Currency.unwrap(key.currency0);
        address token1 = Currency.unwrap(key.currency1);
        if (
            address(key.hooks) != address(this) || token0 >= token1 || token0.code.length == 0
                || token1.code.length == 0 || key.fee > PPM || key.tickSpacing <= 0
                || key.tickSpacing > 32_767
        ) revert InvalidPool();
        id = PoolId.unwrap(key.toId());
        if (_pools[id].maker != address(0)) revert PoolAlreadyRegistered();
        uint8 decimals0 = IERC20Metadata(token0).decimals();
        uint8 decimals1 = IERC20Metadata(token1).decimals();
        if (decimals0 < 6 || decimals0 > 18 || decimals1 < 6 || decimals1 > 18) {
            revert NumericEnvelope();
        }
        CPS.Pool storage p = _pools[id];
        p.key = key;
        p.maker = msg.sender;
        p.baseIsCurrency0 = baseIsCurrency0;
        p.decimals0 = decimals0;
        p.decimals1 = decimals1;
        p.anchor.paused = true;
        p.anchor.lastTouched = uint40(block.timestamp);
        p.controlEpoch = 1;
        p.discountEpoch = 1;
        // Pinned v4 skips our initialization callbacks because we initiate this call.
        poolManager.initialize(key, sqrtPriceX96);
        emit PoolCreated(id, msg.sender, token0, token1, key.fee, key.tickSpacing, baseIsCurrency0);
    }

    function poolKey(bytes32 id) external view returns (PoolKey memory) {
        return _pool(id).key;
    }

    function setKeeper(bytes32 id, address keeper) external nonReentrant {
        CPS.Pool storage p = _makerPool(id);
        p.keeper = keeper;
        _invalidate(p);
        emit KeeperUpdated(id, keeper);
    }

    function setGuardian(bytes32 id, address guardian) external nonReentrant {
        CPS.Pool storage p = _makerPool(id);
        p.guardian = guardian;
        _invalidate(p);
        emit GuardianUpdated(id, guardian);
    }

    function configureRisk(bytes32 id, CPS.RiskConfig calldata cfg) external nonReentrant {
        CPS.Pool storage p = _makerPool(id);
        mathEngine.validateRisk(cfg);
        _checkpoint(p);
        (p.baseDebt, p.quoteDebt) = _used(p);
        p.debtTimestamp = uint40(block.timestamp);
        p.risk = cfg;
        p.configured = true;
        p.requiresFullPublication = true;
        // Risk-floor changes cannot leave previously granted rows with weaker bounds.
        ++p.discountEpoch;
        p.hasDiscounts = false;
        _invalidate(p);
        emit RiskConfigured(id, keccak256(msg.data), p.controlEpoch);
    }

    function pausePool(bytes32 id) external nonReentrant {
        CPS.Pool storage p = _pool(id);
        if (msg.sender != p.maker && msg.sender != p.guardian) revert Unauthorized();
        _checkpoint(p);
        p.anchor.paused = true;
        _invalidate(p);
        emit PoolPaused(id, true, p.controlEpoch);
    }

    function resumePool(bytes32 id) external nonReentrant {
        CPS.Pool storage p = _makerPool(id);
        if (!p.configured) revert NotReady();
        _checkpoint(p);
        p.anchor.paused = false;
        p.anchor.cancelled = false;
        p.anchor.lastTouched = uint40(block.timestamp);
        _invalidate(p);
        emit PoolPaused(id, false, p.controlEpoch);
    }

    function cancelModel(bytes32 id) external nonReentrant {
        CPS.Pool storage p = _pool(id);
        if (msg.sender != p.maker && msg.sender != p.keeper && msg.sender != p.guardian) {
            revert Unauthorized();
        }
        _checkpoint(p);
        p.anchor.cancelled = true;
        // Cancel withdraws the shape; only a full publication can restore trading.
        p.requiresFullPublication = true;
        ++p.nonce;
        _invalidate(p);
        emit ModelCancelled(id, p.nonce, p.controlEpoch);
    }

    function fundPool(bytes32 id, uint128 amount0, uint128 amount1) external {
        _changeInventory(id, amount0, amount1, true);
    }

    function withdrawPool(bytes32 id, uint128 amount0, uint128 amount1) external {
        _changeInventory(id, amount0, amount1, false);
    }

    function _changeInventory(bytes32 id, uint128 amount0, uint128 amount1, bool funded)
        private
        nonReentrant
    {
        CPS.Pool storage p = _makerPool(id);
        _checkAmounts(amount0, amount1);
        _assertSolvent(p);
        _checkpoint(p);
        address token0 = Currency.unwrap(p.key.currency0);
        address token1 = Currency.unwrap(p.key.currency1);
        uint128 baseChange = p.baseIsCurrency0 ? amount0 : amount1;
        if (funded) {
            if (
                uint256(p.stock0) + amount0 > MAX_AMOUNT || uint256(p.stock1) + amount1 > MAX_AMOUNT
            ) revert InvalidAmount();
            p.stock0 += amount0;
            p.stock1 += amount1;
            aggregateLiability[token0] += amount0;
            aggregateLiability[token1] += amount1;
            _shiftInventory(p, -int256(uint256(baseChange)));
        } else {
            if (amount0 > p.stock0 || amount1 > p.stock1) revert InsufficientBacking();
            p.stock0 -= amount0;
            p.stock1 -= amount1;
            aggregateLiability[token0] -= amount0;
            aggregateLiability[token1] -= amount1;
            _shiftInventory(p, int256(uint256(baseChange)));
        }
        _invalidate(p);
        bytes memory data = abi.encode(id, msg.sender, amount0, amount1, funded);
        _pendingUnlock = keccak256(data);
        poolManager.unlock(data);
        if (_pendingUnlock != bytes32(0)) revert InvalidUnlock();
        _assertSolvent(p);
        emit InventoryChanged(id, msg.sender, funded, amount0, amount1);
    }

    function unlockCallback(bytes calldata data) external onlyManager returns (bytes memory) {
        if (!_locked || _pendingUnlock == bytes32(0) || keccak256(data) != _pendingUnlock) {
            revert InvalidUnlock();
        }
        _pendingUnlock = bytes32(0);
        (bytes32 id, address maker, uint128 amount0, uint128 amount1, bool funded) =
            abi.decode(data, (bytes32, address, uint128, uint128, bool));
        CPS.Pool storage p = _pool(id);
        if (maker != p.maker) revert InvalidUnlock();
        _custody(p.key.currency0, maker, amount0, funded);
        _custody(p.key.currency1, maker, amount1, funded);
        return "";
    }

    function _custody(Currency currency, address maker, uint128 amount, bool funded) private {
        if (amount == 0) return;
        if (funded) {
            poolManager.sync(currency);
            IERC20(Currency.unwrap(currency)).safeTransferFrom(maker, address(poolManager), amount);
            if (poolManager.settle() != amount) revert InvalidAmount();
            poolManager.mint(address(this), currency.toId(), amount);
        } else {
            poolManager.burn(address(this), currency.toId(), amount);
            poolManager.take(currency, maker, amount);
        }
    }

    function publishModel(
        bytes32 id,
        CurveTypes.Segment[] calldata bids,
        CurveTypes.Segment[] calldata asks,
        CurveTypes.Controls calldata controls,
        uint128 target,
        CurveTypes.PositionMode mode,
        CPS.Envelope calldata envelope
    ) external nonReentrant {
        CPS.Pool storage p = _publisherPool(id);
        _validateEnvelope(id, p, envelope);
        if (bids.length + asks.length == 0) revert CurveMath.InvalidModel();
        mathEngine.validateModel(bids, asks, controls, p.risk.minSpreadPpm);
        // Replacement and activation are atomic. Invalid endpoints roll back both array writes.
        p.bids = bids;
        p.asks = asks;
        _activate(p, controls, target, mode, envelope);
        p.requiresFullPublication = false;
        ++p.modelVersion;
        emit ModelPublished(id, p.nonce, p.modelVersion, p.controlEpoch, keccak256(msg.data));
    }

    function updateReference(
        bytes32 id,
        CurveTypes.Controls calldata controls,
        uint128 target,
        CurveTypes.PositionMode mode,
        CPS.Envelope calldata envelope
    ) external nonReentrant {
        CPS.Pool storage p = _publisherPool(id);
        if (p.modelVersion == 0 || p.requiresFullPublication) revert NotReady();
        _validateEnvelope(id, p, envelope);
        _activate(p, controls, target, mode, envelope);
        emit ReferenceUpdated(id, p.nonce, p.modelVersion, p.controlEpoch, keccak256(msg.data));
    }

    function setCallerDiscount(bytes32 id, address caller, uint32 ppm) external nonReentrant {
        CPS.Pool storage p = _makerPool(id);
        if (!p.configured || caller == address(0) || ppm > maxCallerDiscount(id)) {
            revert InvalidDiscount();
        }
        _discounts[id][caller] = CPS.Discount(p.discountEpoch, ppm);
        if (ppm != 0) p.hasDiscounts = true;
        _invalidate(p);
        emit CallerDiscountUpdated(id, caller, ppm, p.discountEpoch);
    }

    function maxCallerDiscount(bytes32 id) public view returns (uint32) {
        uint256 s = _pool(id).risk.minSpreadPpm;
        return uint32(PPM * s / (2 * PPM - s));
    }

    function discountPpm(bytes32 id, address caller) public view returns (uint32) {
        CPS.Pool storage p = _pool(id);
        CPS.Discount memory row = _discounts[id][caller];
        return row.epoch == p.discountEpoch ? row.ppm : 0;
    }

    function quote(bytes32 id, address caller, bool zeroForOne, bool exactInput, uint256 specified)
        public
        view
        returns (CPS.Quote memory q)
    {
        CPS.Pool storage p = _pool(id);
        if (p.modelVersion == 0) revert NotReady();
        if (p.anchor.paused || p.anchor.cancelled) revert Paused();
        if (p.anchor.validUntil == 0 || block.timestamp >= p.anchor.validUntil) {
            revert StaleModel();
        }
        if (specified == 0 || specified > MAX_AMOUNT) revert InvalidAmount();
        _assertSolvent(p);
        bool buy = zeroForOne != p.baseIsCurrency0;
        q.positionBefore = effectiveZ(id);
        q.discountPpm = discountPpm(id, caller);
        CurveTypes.Segment[] memory side = buy ? p.asks : p.bids;
        (q.feePips, q.collector) = feeContext(id, zeroForOne);
        HookstreamCurveMathEngine.QuoteInput memory input = HookstreamCurveMathEngine.QuoteInput(
            CurveControls.unpack(p.controlsWord),
            q.positionBefore,
            p.baseIsCurrency0 ? p.decimals0 : p.decimals1,
            p.baseIsCurrency0 ? p.decimals1 : p.decimals0,
            buy,
            exactInput,
            specified,
            q.discountPpm,
            q.feePips,
            MAX_AMOUNT,
            MAX_AMOUNT
        );
        if (buy && exactInput) {
            (uint128 baseUsed, uint128 quoteUsed) = _used(p);
            input.baseLimit = Math.min(
                _baseStock(p),
                Math.min(p.risk.maxBaseTrade, Math.saturatingSub(p.risk.maxBaseVolume, baseUsed))
            );
            input.quoteLimit = Math.min(
                MAX_AMOUNT - _quoteStock(p),
                Math.min(p.risk.maxQuoteTrade, Math.saturatingSub(p.risk.maxQuoteVolume, quoteUsed))
            );
        }
        HookstreamCurveMathEngine.Fill memory f = mathEngine.computeQuote(side, input);
        q.makerIn = f.makerIn;
        q.makerOut = f.makerOut;
        q.takerIn = f.takerIn;
        q.takerOut = f.takerOut;
        q.baseAmount = f.baseAmount;
        q.quoteAmount = f.quoteAmount;
        q.protocolFee = f.protocolFee;
        q.feeCurrency = Currency.unwrap(
            exactInput
                ? (zeroForOne ? p.key.currency1 : p.key.currency0)
                : (zeroForOne ? p.key.currency0 : p.key.currency1)
        );
        int256 next = buy
            ? int256(q.positionBefore) + int256(q.baseAmount)
            : int256(q.positionBefore) - int256(q.baseAmount);
        q.positionAfter = int128(next);
        _quoteRisk(p, q, buy);
        q.nonce = p.nonce;
        q.modelVersion = p.modelVersion;
        q.controlEpoch = p.controlEpoch;
    }

    function feeContext(bytes32 id, bool zeroForOne)
        public
        view
        returns (uint24 feePips, address collector)
    {
        _pool(id);
        (,, uint24 packed,) = poolManager.getSlot0(PoolId.wrap(id));
        feePips = zeroForOne ? packed.getZeroForOneFee() : packed.getOneForZeroFee();
        if (feePips > ProtocolFeeLibrary.MAX_PROTOCOL_FEE) revert InvalidFee();
        if (feePips == 0) return (0, address(0));
        address controller = poolManager.protocolFeeController();
        if (controller.code.length == 0) revert InvalidFeeCollector();
        (bool ok, bytes memory result) =
            controller.staticcall(abi.encodeWithSignature("TOKEN_JAR()"));
        if (!ok || result.length != 32) revert InvalidFeeCollector();
        collector = abi.decode(result, (address));
        if (
            collector == address(0) || collector.code.length == 0 || collector == address(this)
                || collector == address(poolManager)
        ) revert InvalidFeeCollector();
    }

    function effectiveZ(bytes32 id) public view returns (int128) {
        CPS.Pool storage p = _pool(id);
        return CurveRecovery.effectiveZ(
            p.anchor, CurveControls.unpack(p.controlsWord).recoveryRate, uint40(block.timestamp)
        );
    }

    function getState(bytes32 id) external view returns (CPS.State memory s) {
        CPS.Pool storage p = _pool(id);
        s.key = p.key;
        s.maker = p.maker;
        s.keeper = p.keeper;
        s.guardian = p.guardian;
        s.baseIsCurrency0 = p.baseIsCurrency0;
        s.decimals0 = p.decimals0;
        s.decimals1 = p.decimals1;
        s.configured = p.configured;
        s.requiresFullPublication = p.requiresFullPublication;
        s.stock0 = p.stock0;
        s.stock1 = p.stock1;
        s.controls = CurveControls.unpack(p.controlsWord);
        s.anchor = p.anchor;
        s.effectiveZ = effectiveZ(id);
        s.nonce = p.nonce;
        s.modelVersion = p.modelVersion;
        s.controlEpoch = p.controlEpoch;
        s.fillSequence = p.fillSequence;
        s.discountEpoch = p.discountEpoch;
        (s.baseVolumeUsed, s.quoteVolumeUsed) = _used(p);
        s.risk = p.risk;
    }

    function getModel(bytes32 id)
        external
        view
        returns (CurveTypes.Segment[] memory bids, CurveTypes.Segment[] memory asks)
    {
        CPS.Pool storage p = _pool(id);
        return (p.bids, p.asks);
    }

    function beforeInitialize(address, PoolKey calldata, uint160)
        external
        view
        onlyManager
        returns (bytes4)
    {
        revert Unauthorized();
    }

    function beforeAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        bytes calldata
    ) external view onlyManager returns (bytes4) {
        revert OutsideLiquidity();
    }

    function beforeSwap(
        address sender,
        PoolKey calldata key,
        SwapParams calldata params,
        bytes calldata hookData
    ) external onlyManager nonReentrant returns (bytes4, BeforeSwapDelta, uint24) {
        bytes32 id = PoolId.unwrap(key.toId());
        CPS.Pool storage p = _pool(id);
        if (hookData.length != 0) revert HookDataNotEmpty();
        uint160 boundary =
            params.zeroForOne ? TickMath.MIN_SQRT_PRICE + 1 : TickMath.MAX_SQRT_PRICE - 1;
        if (params.sqrtPriceLimitX96 != 0 && params.sqrtPriceLimitX96 != boundary) {
            revert UnsupportedPriceLimit();
        }
        if (params.amountSpecified == type(int256).min) revert InvalidAmount();
        bool exactInput = params.amountSpecified < 0;
        uint256 specified = uint256(exactInput ? -params.amountSpecified : params.amountSpecified);
        CPS.Quote memory q = quote(id, sender, params.zeroForOne, exactInput, specified);
        _fill(p, q, params.zeroForOne);
        emit HookSwap(
            id,
            sender,
            params.zeroForOne ? int256(q.takerIn) : -int256(q.takerOut),
            params.zeroForOne ? -int256(q.takerOut) : int256(q.takerIn),
            q.feePips
        );
        emit CurveFill(
            id,
            p.nonce,
            p.fillSequence,
            q.baseAmount,
            q.positionAfter,
            q.feeCurrency,
            q.protocolFee,
            q.collector
        );
        return (
            IHooks.beforeSwap.selector,
            toBeforeSwapDelta(
                int128(exactInput ? int256(specified) : -int256(specified)),
                int128(exactInput ? -int256(q.takerOut) : int256(q.takerIn))
            ),
            0
        );
    }

    function _fill(CPS.Pool storage p, CPS.Quote memory q, bool zeroForOne) private {
        _checkpoint(p);
        bool buy = zeroForOne != p.baseIsCurrency0;
        (uint128 usedBase, uint128 usedQuote) = _used(p);
        p.baseDebt = uint128(uint256(usedBase) + (buy ? q.makerOut : q.takerIn));
        p.quoteDebt = uint128(uint256(usedQuote) + (buy ? q.takerIn : q.makerOut));
        p.debtTimestamp = uint40(block.timestamp);
        p.anchor.z = q.positionAfter;
        p.anchor.lastTouched = uint40(block.timestamp);
        ++p.fillSequence;
        Currency input = zeroForOne ? p.key.currency0 : p.key.currency1;
        Currency output = zeroForOne ? p.key.currency1 : p.key.currency0;
        if (zeroForOne) {
            p.stock0 += uint128(q.makerIn);
            p.stock1 -= uint128(q.makerOut);
        } else {
            p.stock1 += uint128(q.makerIn);
            p.stock0 -= uint128(q.makerOut);
        }
        aggregateLiability[Currency.unwrap(input)] += q.makerIn;
        aggregateLiability[Currency.unwrap(output)] -= q.makerOut;
        poolManager.burn(address(this), output.toId(), q.makerOut);
        poolManager.mint(address(this), input.toId(), q.makerIn);
        if (q.protocolFee != 0) {
            poolManager.take(Currency.wrap(q.feeCurrency), q.collector, q.protocolFee);
        }
        _assertSolvent(p);
    }

    function _quoteRisk(CPS.Pool storage p, CPS.Quote memory q, bool buy) private view {
        uint256 baseLeg = buy ? q.makerOut : q.takerIn;
        uint256 quoteLeg = buy ? q.takerIn : q.makerOut;
        if (
            q.takerIn > MAX_AMOUNT || q.takerOut > MAX_AMOUNT || baseLeg > p.risk.maxBaseTrade
                || quoteLeg > p.risk.maxQuoteTrade
        ) revert TradeCap();
        uint256 stockIn = buy ? _quoteStock(p) : _baseStock(p);
        uint256 stockOut = buy ? _baseStock(p) : _quoteStock(p);
        if (stockOut < q.makerOut) revert InsufficientBacking();
        if (stockIn + q.makerIn > MAX_AMOUNT) revert TradeCap();
        (uint128 usedBase, uint128 usedQuote) = _used(p);
        if (uint256(usedBase) + baseLeg > p.risk.maxBaseVolume) revert BaseVolumeCap();
        if (uint256(usedQuote) + quoteLeg > p.risk.maxQuoteVolume) revert VolumeCap();
    }

    function _validateEnvelope(bytes32 id, CPS.Pool storage p, CPS.Envelope calldata e)
        private
        view
    {
        if (
            e.poolId != id || e.expectedModelVersion != p.modelVersion
                || e.controlEpoch != p.controlEpoch
        ) revert StateChanged();
        if (e.nonce != p.nonce + 1) revert InvalidNonce();
        if (
            e.observedAt > block.timestamp || e.validUntil <= block.timestamp
                || uint256(e.validUntil) > uint256(e.observedAt) + p.risk.maxModelAge
                || block.timestamp - e.observedAt > p.risk.maxModelAge
        ) revert InvalidEnvelope();
        uint128 b = _baseStock(p);
        uint128 q = _quoteStock(p);
        if (
            e.minBase > e.maxBase || e.minQuote > e.maxQuote || b < e.minBase || b > e.maxBase
                || q < e.minQuote || q > e.maxQuote
        ) revert InventoryOutsideGuard();
        _assertSolvent(p);
    }

    function _position(CPS.Pool storage p, uint128 target, CurveTypes.PositionMode mode)
        private
        view
        returns (int128)
    {
        if (mode == CurveTypes.PositionMode.Keep) {
            if (target != 0 || p.modelVersion == 0) revert InvalidPositionIntent();
            return p.anchor.z;
        }
        if (target > p.risk.maxTargetBaseRaw) revert InvalidPositionIntent();
        return int128(int256(uint256(target)) - int256(uint256(_baseStock(p))));
    }

    function _activate(
        CPS.Pool storage p,
        CurveTypes.Controls calldata controls,
        uint128 target,
        CurveTypes.PositionMode mode,
        CPS.Envelope calldata envelope
    ) private {
        _checkpoint(p);
        int128 z = _position(p, target, mode);
        p.controlsWord = mathEngine.validateControls(
            controls,
            p.risk,
            _bounds(p.bids),
            _bounds(p.asks),
            z,
            p.baseIsCurrency0 ? p.decimals0 : p.decimals1,
            p.baseIsCurrency0 ? p.decimals1 : p.decimals0,
            p.hasDiscounts
        );
        p.anchor = CurveTypes.RecoveryAnchor(
            z, uint40(block.timestamp), envelope.validUntil, false, false
        );
        p.nonce = envelope.nonce;
    }

    function _bounds(CurveTypes.Segment[] storage side)
        private
        view
        returns (HookstreamCurveMathEngine.SideBounds memory b)
    {
        if (side.length != 0) {
            CurveTypes.Segment storage last = side[side.length - 1];
            b = HookstreamCurveMathEngine.SideBounds(
                side[0].leftRaw, last.rightRaw, last.rightFactorX18
            );
        }
    }

    function _checkpoint(CPS.Pool storage p) private {
        if (p.anchor.paused || p.anchor.cancelled) return;
        p.anchor.z = CurveRecovery.effectiveZ(
            p.anchor, CurveControls.unpack(p.controlsWord).recoveryRate, uint40(block.timestamp)
        );
        uint40 through = uint40(block.timestamp) < p.anchor.validUntil
            ? uint40(block.timestamp)
            : p.anchor.validUntil;
        if (through > p.anchor.lastTouched) p.anchor.lastTouched = through;
    }

    function _invalidate(CPS.Pool storage p) private {
        _checkpoint(p);
        p.anchor.validUntil = 0;
        ++p.controlEpoch;
    }

    function _shiftInventory(CPS.Pool storage p, int256 delta) private {
        int256 next = int256(p.anchor.z) + delta;
        if (next < type(int128).min || next > type(int128).max) revert NumericEnvelope();
        p.anchor.z = int128(next);
        p.anchor.lastTouched = uint40(block.timestamp);
    }

    function _used(CPS.Pool storage p) private view returns (uint128 base, uint128 quoteUsed) {
        base = p.baseDebt;
        quoteUsed = p.quoteDebt;
        if (!p.configured || p.risk.volumeWindow == 0) return (base, quoteUsed);
        uint256 elapsed = block.timestamp - p.debtTimestamp;
        return (
            _decayDebt(base, p.risk.maxBaseVolume, p.risk.volumeWindow, elapsed),
            _decayDebt(quoteUsed, p.risk.maxQuoteVolume, p.risk.volumeWindow, elapsed)
        );
    }

    function _decayDebt(uint128 debt, uint128 cap, uint32 window, uint256 elapsed)
        private
        pure
        returns (uint128)
    {
        if (debt == 0) return 0;
        // debt*window is at most 159 bits. Below the clearing time, cap*elapsed
        // is bounded by that same product, so ordinary multiplication is exact.
        uint256 clearing = (uint256(debt) * window + cap - 1) / cap;
        if (elapsed >= clearing) return 0;
        return uint128(uint256(debt) - uint256(cap) * elapsed / window);
    }

    function _baseStock(CPS.Pool storage p) private view returns (uint128) {
        return p.baseIsCurrency0 ? p.stock0 : p.stock1;
    }

    function _quoteStock(CPS.Pool storage p) private view returns (uint128) {
        return p.baseIsCurrency0 ? p.stock1 : p.stock0;
    }

    function _checkAmounts(uint128 a, uint128 b) private pure {
        if (a == 0 && b == 0) revert InvalidAmount();
    }

    function _assertSolvent(CPS.Pool storage p) private view {
        address t0 = Currency.unwrap(p.key.currency0);
        address t1 = Currency.unwrap(p.key.currency1);
        if (
            poolManager.balanceOf(address(this), p.key.currency0.toId()) < aggregateLiability[t0]
                || poolManager.balanceOf(address(this), p.key.currency1.toId())
                    < aggregateLiability[t1]
        ) revert ClaimsDeficit();
    }

    function _pool(bytes32 id) private view returns (CPS.Pool storage p) {
        p = _pools[id];
        if (p.maker == address(0)) revert UnknownPool();
    }

    function _makerPool(bytes32 id) private view returns (CPS.Pool storage p) {
        p = _pool(id);
        if (msg.sender != p.maker) revert Unauthorized();
    }

    function _publisherPool(bytes32 id) private view returns (CPS.Pool storage p) {
        p = _pool(id);
        if (msg.sender != p.maker && msg.sender != p.keeper) revert Unauthorized();
        if (!p.configured) revert NotReady();
        if (p.anchor.paused || p.anchor.cancelled) revert Paused();
    }

    fallback() external {
        revert UnsupportedCallback();
    }
}
