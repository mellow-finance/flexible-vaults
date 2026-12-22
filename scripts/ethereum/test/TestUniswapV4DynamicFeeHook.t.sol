// SPDX-License-Identifier: BUSL-1.1
pragma solidity 0.8.25;

import {IAllowanceTransfer, IPositionManagerV4} from "../../common/interfaces/IPositionManagerV4.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {TickMath} from "../../common/libraries/TickMath.sol";
import "../Constants.sol";
import "forge-std/Test.sol";

interface IPoolManagerMinimal {
    struct SwapParams {
        bool zeroForOne;
        int256 amountSpecified;
        uint160 sqrtPriceLimitX96;
    }

    function initialize(IPositionManagerV4.PoolKey memory key, uint160 sqrtPriceX96) external returns (int24 tick);
    function unlock(bytes calldata data) external returns (bytes memory);
    function swap(
        IPositionManagerV4.PoolKey memory key,
        SwapParams memory params,
        bytes calldata hookData
    ) external returns (int256 delta);
    function sync(address currency) external;
    function settle() external payable returns (uint256 paid);
    function take(address currency, address to, uint256 amount) external;
}

interface ILiquidityShieldHookView {
    function defaultPoolFeeBps() external view returns (uint24);
}

/// @notice Minimal non-custodial swapper for verifying fallback swaps on a dynamic-fee v4 pool.
contract MinimalFallbackSwapper {
    using SafeERC20 for IERC20;

    IPoolManagerMinimal public immutable poolManager;

    constructor(address _poolManager) {
        poolManager = IPoolManagerMinimal(_poolManager);
    }

    function swapExactIn(
        IPositionManagerV4.PoolKey memory key,
        bool zeroForOne,
        uint256 amountIn,
        bytes memory hookData
    ) external returns (int128 amount0Delta, int128 amount1Delta) {
        bytes memory res = poolManager.unlock(abi.encode(msg.sender, key, zeroForOne, amountIn, hookData));
        return abi.decode(res, (int128, int128));
    }

    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        require(msg.sender == address(poolManager), "only PoolManager");
        (
            address payer,
            IPositionManagerV4.PoolKey memory key,
            bool zeroForOne,
            uint256 amountIn,
            bytes memory hookData
        ) = abi.decode(data, (address, IPositionManagerV4.PoolKey, bool, uint256, bytes));

        uint160 sqrtPriceLimitX96 = zeroForOne
            ? TickMath.MIN_SQRT_RATIO + 1
            : TickMath.MAX_SQRT_RATIO - 1;

        int256 rawDelta = poolManager.swap(
            key,
            IPoolManagerMinimal.SwapParams({
                zeroForOne: zeroForOne,
                amountSpecified: -int256(amountIn),
                sqrtPriceLimitX96: sqrtPriceLimitX96
            }),
            hookData
        );

        int128 amount0 = int128(rawDelta >> 128);
        int128 amount1 = int128(rawDelta);

        if (amount0 < 0) {
            uint256 owe0 = uint256(uint128(-amount0));
            poolManager.sync(key.currency0);
            IERC20(key.currency0).safeTransferFrom(payer, address(poolManager), owe0);
            poolManager.settle();
        } else if (amount0 > 0) {
            poolManager.take(key.currency0, payer, uint256(uint128(amount0)));
        }

        if (amount1 < 0) {
            uint256 owe1 = uint256(uint128(-amount1));
            poolManager.sync(key.currency1);
            IERC20(key.currency1).safeTransferFrom(payer, address(poolManager), owe1);
            poolManager.settle();
        } else if (amount1 > 0) {
            poolManager.take(key.currency1, payer, uint256(uint128(amount1)));
        }

        return abi.encode(amount0, amount1);
    }
}

/// @title TestUniswapV4DynamicFeeHook
/// @notice Mainnet-fork compatibility test proving Mellow's Uniswap v4 subvault flows
///         (initialize, mint, increaseLiquidity, decreaseLiquidity, collect, and fallback swap)
///         operate cleanly on a DYNAMIC_FEE_FLAG (0x800000) pool attached to LiquidityShieldV4Hook (0x00C4).
contract TestUniswapV4DynamicFeeHook is Test {
    using SafeERC20 for IERC20;

    /// @dev Verified Ethereum Mainnet LiquidityShieldV4Hook (bitmask 0x00C4: beforeSwap, afterSwap, afterSwapReturnsDelta)
    address internal constant LIQUIDITY_SHIELD_HOOK = 0x2aceC20899F7C7a75d4a9950912B41c5Fb3640c4;
    /// @dev Canonical Ethereum Mainnet Uniswap v4 PoolManager
    address internal constant UNISWAP_V4_POOL_MANAGER = 0x000000000004444c5dc75cB358380D2e3dE08A90;
    /// @dev LPFeeLibrary.DYNAMIC_FEE_FLAG
    uint24 internal constant DYNAMIC_FEE_FLAG = 0x800000;

    IPositionManagerV4.PoolKey internal poolKey;
    MinimalFallbackSwapper internal swapper;
    address internal subvault;
    address internal trader;

    function setUp() public {
        vm.createSelectFork(vm.envString("MAINNET_RPC"));

        subvault = makeAddr("mellowSubvault");
        trader = makeAddr("trader");
        swapper = new MinimalFallbackSwapper(UNISWAP_V4_POOL_MANAGER);

        // Ensure strict currency0 < currency1 ordering (Mainnet USDC 0xA0b8... < WETH 0xC02a...)
        require(Constants.USDC < Constants.WETH, "currency order");
        poolKey = IPositionManagerV4.PoolKey({
            currency0: Constants.USDC,
            currency1: Constants.WETH,
            fee: DYNAMIC_FEE_FLAG,
            tickSpacing: 10,
            hooks: LIQUIDITY_SHIELD_HOOK
        });

        deal(Constants.USDC, subvault, 200_000e6);
        deal(Constants.WETH, subvault, 100e18);
        deal(Constants.USDC, trader, 10_000e6);
    }

    function _approvePositionManager(address owner_) internal {
        address permit2 = IPositionManagerV4(Constants.UNISWAP_V4_POSITION_MANAGER).permit2();
        IERC20(Constants.USDC).forceApprove(permit2, type(uint256).max);
        IERC20(Constants.WETH).forceApprove(permit2, type(uint256).max);
        IAllowanceTransfer(permit2).approve(
            Constants.USDC, Constants.UNISWAP_V4_POSITION_MANAGER, type(uint160).max, type(uint48).max
        );
        IAllowanceTransfer(permit2).approve(
            Constants.WETH, Constants.UNISWAP_V4_POSITION_MANAGER, type(uint160).max, type(uint48).max
        );
        assertTrue(owner_ != address(0));
    }

    function test_mellowSubvaultLifecycleWithDynamicFeeHook() public {
        // 1. Verify hook code is live on Mainnet and default fallback fee is 5 bps (500 pips)
        assertGt(LIQUIDITY_SHIELD_HOOK.code.length, 0, "hook not deployed");
        assertEq(ILiquidityShieldHookView(LIQUIDITY_SHIELD_HOOK).defaultPoolFeeBps(), 500, "unexpected fallback fee");

        // 2. Initialize dynamic-fee pool at ~1:1 tick (or skip if already initialized on fork)
        int24 initTick = 0;
        uint160 sqrtPriceX96 = TickMath.getSqrtRatioAtTick(initTick);
        try IPoolManagerMinimal(UNISWAP_V4_POOL_MANAGER).initialize(poolKey, sqrtPriceX96) {} catch {}

        // 3. Mint LP NFT from subvault via Mellow's exact PositionManager action encoding (hookData = "")
        vm.startPrank(subvault);
        _approvePositionManager(subvault);

        uint256 tokenId = IPositionManagerV4(Constants.UNISWAP_V4_POSITION_MANAGER).nextTokenId();
        bytes memory mintActions = abi.encodePacked(uint8(0x02), uint8(0x0d)); // MINT_POSITION, SETTLE_PAIR
        bytes[] memory mintParams = new bytes[](2);
        mintParams[0] = abi.encode(poolKey, int24(-600), int24(600), uint256(1e12), uint128(100_000e6), uint128(50e18), subvault, bytes(""));
        mintParams[1] = abi.encode(Constants.USDC, Constants.WETH);

        IPositionManagerV4(Constants.UNISWAP_V4_POSITION_MANAGER).modifyLiquidities(
            abi.encode(mintActions, mintParams), block.timestamp + 1 hours
        );
        assertEq(IPositionManagerV4(Constants.UNISWAP_V4_POSITION_MANAGER).ownerOf(tokenId), subvault, "subvault should own NFT");

        // 4. Increase liquidity (mirrors UniswapV4Library.makeIncreaseLiquidityUnlockData)
        bytes memory incActions = abi.encodePacked(uint8(0x00), uint8(0x0d)); // INCREASE_LIQUIDITY, SETTLE_PAIR
        bytes[] memory incParams = new bytes[](2);
        incParams[0] = abi.encode(tokenId, uint256(5e11), uint128(50_000e6), uint128(25e18), bytes(""));
        incParams[1] = abi.encode(Constants.USDC, Constants.WETH);
        IPositionManagerV4(Constants.UNISWAP_V4_POSITION_MANAGER).modifyLiquidities(
            abi.encode(incActions, incParams), block.timestamp + 1 hours
        );
        vm.stopPrank();

        // 5. Execute permissionless swap with empty hookData ("") -> triggers 5 bps calm fallback without reverting
        vm.startPrank(trader);
        IERC20(Constants.USDC).forceApprove(address(swapper), 1_000e6);
        (int128 d0, int128 d1) = swapper.swapExactIn(poolKey, true, 1_000e6, bytes(""));
        vm.stopPrank();
        assertLt(d0, 0, "trader paid USDC");
        assertGt(d1, 0, "trader received WETH");

        // 6. Verify zero principal custody on hook contract
        assertEq(IERC20(Constants.USDC).balanceOf(LIQUIDITY_SHIELD_HOOK), 0, "hook must not custody USDC");
        assertEq(IERC20(Constants.WETH).balanceOf(LIQUIDITY_SHIELD_HOOK), 0, "hook must not custody WETH");

        // 7. Decrease liquidity + collect fees back to subvault (mirrors UniswapV4Library.makeDecreaseLiquidityUnlockData)
        vm.startPrank(subvault);
        bytes memory decActions = abi.encodePacked(uint8(0x01), uint8(0x11)); // DECREASE_LIQUIDITY, TAKE_PAIR
        bytes[] memory decParams = new bytes[](2);
        decParams[0] = abi.encode(tokenId, uint256(1e12), uint128(0), uint128(0), bytes(""));
        decParams[1] = abi.encode(Constants.USDC, Constants.WETH, subvault);
        IPositionManagerV4(Constants.UNISWAP_V4_POSITION_MANAGER).modifyLiquidities(
            abi.encode(decActions, decParams), block.timestamp + 1 hours
        );
        vm.stopPrank();
    }
}
