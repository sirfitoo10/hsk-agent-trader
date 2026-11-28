// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestToken} from "../src/TestToken.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {AgentTrader} from "../src/AgentTrader.sol";

/// @notice Deploys the Track-1 stack and seeds the market:
///         two test tokens, the AMM with 10,000/10,000 liquidity, and the AgentTrader
///         funded with 1,000 of each token. The agent address + rails come from env:
///         AGENT_ADDRESS, MAX_TRADE (default 50e18), DAILY_CAP (default 500e18),
///         MIN_INTERVAL (default 60 seconds).
contract Deploy is Script {
    function run() external returns (TestToken tokenA, TestToken tokenB, MiniAMM amm, AgentTrader trader) {
        address agent = vm.envAddress("AGENT_ADDRESS");
        uint256 maxTrade = vm.envOr("MAX_TRADE", uint256(50 ether));
        uint256 dailyCap = vm.envOr("DAILY_CAP", uint256(500 ether));
        uint256 minInterval = vm.envOr("MIN_INTERVAL", uint256(60));
        vm.startBroadcast();
        tokenA = new TestToken("Token X", "TKX");
        tokenB = new TestToken("HashKey Dollar", "HSKD");
        amm = new MiniAMM(IERC20(address(tokenA)), IERC20(address(tokenB)));
        tokenA.mint(msg.sender, 11_000 ether);
        tokenB.mint(msg.sender, 11_000 ether);
        tokenA.approve(address(amm), 10_000 ether);
        tokenB.approve(address(amm), 10_000 ether);
        amm.addLiquidity(10_000 ether, 10_000 ether);
        trader = new AgentTrader(amm);
        tokenA.approve(address(trader), 1_000 ether);
        tokenB.approve(address(trader), 1_000 ether);
        trader.fund(IERC20(address(tokenA)), 1_000 ether);
        trader.fund(IERC20(address(tokenB)), 1_000 ether);
        trader.setAgent(agent, maxTrade, dailyCap, minInterval);
        vm.stopBroadcast();
    }
}
