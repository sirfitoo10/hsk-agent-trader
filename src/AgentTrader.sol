// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {MiniAMM} from "./MiniAMM.sol";

/// @title AgentTrader
/// @notice The on-chain rails for an AI trading agent on HashKey Chain. The agent's key
///         can do exactly one thing — swap through the MiniAMM — and only inside limits
///         the owner set and the contract enforces:
///           · a maximum size per trade,
///           · a maximum total volume per UTC day,
///           · a minimum interval between trades (no runaway loops),
///           · an owner pause / revoke switch, effective immediately.
///         The strategy itself lives off-chain (see agent/ in this repo): the agent reads
///         the AMM price, compares it with a reference price, and only trades when the
///         signal and every rail agree. Each executed trade emits an event carrying the
///         pre-trade spot price, so anyone can replay why the trade happened.
/// @dev Funds for trading sit in this contract. Only the owner can withdraw them or
///      change the rails. The agent can never withdraw, redirect, or exceed the caps.
contract AgentTrader is Ownable {
    using SafeERC20 for IERC20;

    MiniAMM public immutable amm;

    address public agent;
    uint256 public maxTradeAmount;
    uint256 public dailyVolumeCap;
    uint256 public minIntervalSeconds;
    bool public paused;

    uint256 public lastTradeAt;
    mapping(uint256 day => uint256 volume) public volumeOnDay;

    event Funded(address indexed from, address indexed token, uint256 amount);
    event AgentSet(address indexed agent, uint256 maxTradeAmount, uint256 dailyVolumeCap, uint256 minIntervalSeconds);
    event AgentRevoked();
    event PausedSet(bool paused);
    event Withdrawn(address indexed token, uint256 amount);
    event TradeExecuted(
        address indexed agent,
        address indexed tokenIn,
        uint256 amountIn,
        address tokenOut,
        uint256 amountOut,
        uint256 spotPriceAinBBefore
    );

    error NotAgent();
    error TraderPaused();
    error OverMaxTrade(uint256 amount, uint256 cap);
    error OverDailyVolume(uint256 amount, uint256 volumeToday, uint256 cap);
    error TooSoon(uint256 lastTradeAt, uint256 minIntervalSeconds);
    error ZeroAddress();

    constructor(MiniAMM amm_) Ownable(msg.sender) {
        if (address(amm_) == address(0)) revert ZeroAddress();
        amm = amm_;
    }

    /// @notice Fund the trading balance (anyone may top up; only the owner withdraws).
    function fund(IERC20 token, uint256 amount) external {
        token.safeTransferFrom(msg.sender, address(this), amount);
        emit Funded(msg.sender, address(token), amount);
    }

    /// @notice Set or replace the agent and all rails. Owner only.
    function setAgent(address agent_, uint256 maxTrade_, uint256 dailyCap_, uint256 minInterval_)
        external
        onlyOwner
    {
        agent = agent_;
        maxTradeAmount = maxTrade_;
        dailyVolumeCap = dailyCap_;
        minIntervalSeconds = minInterval_;
        emit AgentSet(agent_, maxTrade_, dailyCap_, minInterval_);
    }

    /// @notice Revoke the agent immediately. Owner only.
    function revokeAgent() external onlyOwner {
        agent = address(0);
        emit AgentRevoked();
    }

    /// @notice Freeze or unfreeze trading. Owner only.
    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedSet(paused_);
    }

    /// @notice Withdraw trading funds back to the owner. Owner only.
    function withdraw(IERC20 token, uint256 amount) external onlyOwner {
        token.safeTransfer(owner(), amount);
        emit Withdrawn(address(token), amount);
    }

    /// @notice Execute one swap through the AMM if every rail passes. Agent only.
    function executeSwap(address tokenIn, uint256 amountIn, uint256 minOut) external returns (uint256 amountOut) {
        if (msg.sender != agent) revert NotAgent();
        if (paused) revert TraderPaused();
        if (amountIn > maxTradeAmount) revert OverMaxTrade(amountIn, maxTradeAmount);
        uint256 day = block.timestamp / 1 days;
        uint256 volume = volumeOnDay[day];
        if (volume + amountIn > dailyVolumeCap) revert OverDailyVolume(amountIn, volume, dailyVolumeCap);
        if (lastTradeAt != 0 && block.timestamp < lastTradeAt + minIntervalSeconds) {
            revert TooSoon(lastTradeAt, minIntervalSeconds);
        }
        volumeOnDay[day] = volume + amountIn;
        lastTradeAt = block.timestamp;
        uint256 spotBefore = amm.spotPriceAinB();
        IERC20(tokenIn).forceApprove(address(amm), amountIn);
        amountOut = amm.swapExactIn(tokenIn, amountIn, minOut);
        address tokenOut = tokenIn == address(amm.tokenA()) ? address(amm.tokenB()) : address(amm.tokenA());
        emit TradeExecuted(msg.sender, tokenIn, amountIn, tokenOut, amountOut, spotBefore);
    }

    /// @notice Volume traded in the current UTC day window.
    function volumeToday() external view returns (uint256) {
        return volumeOnDay[block.timestamp / 1 days];
    }
}
