// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title MiniAMM
/// @notice A minimal constant-product (x·y=k) AMM for one token pair, with a 0.3% swap
///         fee kept in the pool. It exists so the trading agent has a real, verifiable
///         on-chain market on HashKey Chain testnet: every price it reads and every
///         trade it makes is a public reserve state and a public transaction.
/// @dev Deliberately small and auditable: LP shares are this contract's own ERC-20,
///      swaps are exact-input with a caller-set minimum output (slippage guard), and
///      reserves are always the contract's actual token balances.
contract MiniAMM is ERC20 {
    using SafeERC20 for IERC20;

    IERC20 public immutable tokenA;
    IERC20 public immutable tokenB;
    uint256 public constant FEE_BPS = 30; // 0.30%

    event LiquidityAdded(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event LiquidityRemoved(address indexed provider, uint256 amountA, uint256 amountB, uint256 shares);
    event Swap(
        address indexed trader, address indexed tokenIn, uint256 amountIn, address tokenOut, uint256 amountOut
    );

    error ZeroAmount();
    error ZeroAddress();
    error WrongToken();
    error Slippage(uint256 amountOut, uint256 minOut);
    error EmptyPool();

    constructor(IERC20 tokenA_, IERC20 tokenB_) ERC20("MiniAMM LP", "MLP") {
        if (address(tokenA_) == address(0) || address(tokenB_) == address(0)) revert ZeroAddress();
        tokenA = tokenA_;
        tokenB = tokenB_;
    }

    function getReserves() public view returns (uint256 reserveA, uint256 reserveB) {
        return (tokenA.balanceOf(address(this)), tokenB.balanceOf(address(this)));
    }

    /// @notice Spot price of tokenA in tokenB, scaled by 1e18 (how much B one A buys,
    ///         before fees and slippage).
    function spotPriceAinB() external view returns (uint256) {
        (uint256 reserveA, uint256 reserveB) = getReserves();
        if (reserveA == 0) revert EmptyPool();
        return (reserveB * 1e18) / reserveA;
    }

    /// @notice Provide both tokens; receive LP shares proportional to the deposit.
    function addLiquidity(uint256 amountA, uint256 amountB) external returns (uint256 shares) {
        if (amountA == 0 || amountB == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        (uint256 reserveA, uint256 reserveB) = getReserves();
        tokenA.safeTransferFrom(msg.sender, address(this), amountA);
        tokenB.safeTransferFrom(msg.sender, address(this), amountB);
        if (supply == 0) {
            shares = _sqrt(amountA * amountB);
        } else {
            uint256 shareA = (amountA * supply) / reserveA;
            uint256 shareB = (amountB * supply) / reserveB;
            shares = shareA < shareB ? shareA : shareB;
        }
        if (shares == 0) revert ZeroAmount();
        _mint(msg.sender, shares);
        emit LiquidityAdded(msg.sender, amountA, amountB, shares);
    }

    /// @notice Burn LP shares and withdraw the proportional share of both tokens.
    function removeLiquidity(uint256 shares) external returns (uint256 amountA, uint256 amountB) {
        if (shares == 0) revert ZeroAmount();
        uint256 supply = totalSupply();
        (uint256 reserveA, uint256 reserveB) = getReserves();
        amountA = (shares * reserveA) / supply;
        amountB = (shares * reserveB) / supply;
        _burn(msg.sender, shares);
        tokenA.safeTransfer(msg.sender, amountA);
        tokenB.safeTransfer(msg.sender, amountB);
        emit LiquidityRemoved(msg.sender, amountA, amountB, shares);
    }

    /// @notice Swap an exact input for as much of the other token as the curve gives,
    ///         reverting if the output is below `minOut`.
    function swapExactIn(address tokenIn, uint256 amountIn, uint256 minOut) external returns (uint256 amountOut) {
        if (amountIn == 0) revert ZeroAmount();
        bool inIsA = tokenIn == address(tokenA);
        if (!inIsA && tokenIn != address(tokenB)) revert WrongToken();
        (uint256 reserveA, uint256 reserveB) = getReserves();
        (uint256 reserveIn, uint256 reserveOut) = inIsA ? (reserveA, reserveB) : (reserveB, reserveA);
        if (reserveIn == 0 || reserveOut == 0) revert EmptyPool();
        uint256 amountInAfterFee = amountIn - (amountIn * FEE_BPS) / 10_000;
        amountOut = (amountInAfterFee * reserveOut) / (reserveIn + amountInAfterFee);
        if (amountOut < minOut) revert Slippage(amountOut, minOut);
        IERC20(tokenIn).safeTransferFrom(msg.sender, address(this), amountIn);
        (inIsA ? tokenB : tokenA).safeTransfer(msg.sender, amountOut);
        emit Swap(msg.sender, tokenIn, amountIn, inIsA ? address(tokenB) : address(tokenA), amountOut);
    }

    function _sqrt(uint256 x) private pure returns (uint256 y) {
        if (x == 0) return 0;
        y = x;
        uint256 z = (x + 1) / 2;
        while (z < y) {
            y = z;
            z = (x / z + z) / 2;
        }
    }
}
