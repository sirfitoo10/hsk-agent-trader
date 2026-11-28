// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {TestToken} from "../src/TestToken.sol";
import {MiniAMM} from "../src/MiniAMM.sol";
import {AgentTrader} from "../src/AgentTrader.sol";

contract TradingBase is Test {
    TestToken internal tokenA;
    TestToken internal tokenB;
    MiniAMM internal amm;

    uint256 internal constant SEED = 10_000 ether;

    function setUp() public virtual {
        tokenA = new TestToken("Token X", "TKX");
        tokenB = new TestToken("HashKey Dollar", "HSKD");
        amm = new MiniAMM(IERC20(address(tokenA)), IERC20(address(tokenB)));
        tokenA.mint(address(this), SEED * 10);
        tokenB.mint(address(this), SEED * 10);
        tokenA.approve(address(amm), type(uint256).max);
        tokenB.approve(address(amm), type(uint256).max);
        amm.addLiquidity(SEED, SEED);
    }
}

contract MiniAMMTest is TradingBase {
    function test_seedLiquidityAndPrice() public view {
        (uint256 ra, uint256 rb) = amm.getReserves();
        assertEq(ra, SEED);
        assertEq(rb, SEED);
        assertEq(amm.spotPriceAinB(), 1e18);
        assertEq(amm.balanceOf(address(this)), SEED); // sqrt(1e4 * 1e4) shares
    }

    function test_swapMathAndFee() public {
        uint256 amountIn = 100 ether;
        uint256 expected = (amountIn * 9970 / 10_000) * SEED / (SEED + amountIn * 9970 / 10_000);
        uint256 before = tokenB.balanceOf(address(this));
        uint256 out = amm.swapExactIn(address(tokenA), amountIn, 0);
        assertEq(out, expected);
        assertEq(tokenB.balanceOf(address(this)) - before, out);
        (uint256 ra, uint256 rb) = amm.getReserves();
        assertTrue(ra * rb > SEED * SEED, "k must grow by the fee");
    }

    function test_swapSlippageReverts() public {
        vm.expectRevert();
        amm.swapExactIn(address(tokenA), 100 ether, 99 ether); // curve gives ~98.7
    }

    function test_swapWrongTokenReverts() public {
        TestToken other = new TestToken("Other", "OTH");
        vm.expectRevert(MiniAMM.WrongToken.selector);
        amm.swapExactIn(address(other), 1 ether, 0);
    }

    function test_removeLiquidity() public {
        uint256 shares = amm.balanceOf(address(this));
        uint256 balA = tokenA.balanceOf(address(this));
        (uint256 outA, uint256 outB) = amm.removeLiquidity(shares / 2);
        assertEq(outA, SEED / 2);
        assertEq(outB, SEED / 2);
        assertEq(tokenA.balanceOf(address(this)) - balA, SEED / 2);
    }
}

contract AgentTraderTest is TradingBase {
    AgentTrader internal trader;
    address internal agent = makeAddr("agent");
    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        trader = new AgentTrader(amm);
        tokenA.mint(address(this), 1_000 ether);
        tokenB.mint(address(this), 1_000 ether);
        tokenA.approve(address(trader), type(uint256).max);
        tokenB.approve(address(trader), type(uint256).max);
        trader.fund(IERC20(address(tokenA)), 1_000 ether);
        trader.fund(IERC20(address(tokenB)), 1_000 ether);
        // rails: max 50 per trade, 120 per day, 60s between trades
        trader.setAgent(agent, 50 ether, 120 ether, 60);
    }

    function test_agentSwapHappyPath() public {
        vm.prank(agent);
        uint256 out = trader.executeSwap(address(tokenA), 40 ether, 0);
        assertTrue(out > 0);
        assertEq(tokenB.balanceOf(address(trader)), 1_000 ether + out);
        assertEq(trader.volumeToday(), 40 ether);
    }

    function test_nonAgentReverts() public {
        vm.prank(stranger);
        vm.expectRevert(AgentTrader.NotAgent.selector);
        trader.executeSwap(address(tokenA), 10 ether, 0);
    }

    function test_overMaxTradeReverts() public {
        vm.prank(agent);
        vm.expectRevert(abi.encodeWithSelector(AgentTrader.OverMaxTrade.selector, 60 ether, 50 ether));
        trader.executeSwap(address(tokenA), 60 ether, 0);
    }

    function test_dailyVolumeCapReverts() public {
        vm.startPrank(agent);
        trader.executeSwap(address(tokenA), 50 ether, 0);
        vm.warp(block.timestamp + 61);
        trader.executeSwap(address(tokenA), 50 ether, 0);
        vm.warp(block.timestamp + 61);
        vm.expectRevert(
            abi.encodeWithSelector(AgentTrader.OverDailyVolume.selector, 30 ether, 100 ether, 120 ether)
        );
        trader.executeSwap(address(tokenA), 30 ether, 0);
        vm.stopPrank();
    }

    function test_cooldownReverts() public {
        vm.startPrank(agent);
        trader.executeSwap(address(tokenA), 10 ether, 0);
        vm.expectRevert();
        trader.executeSwap(address(tokenA), 10 ether, 0);
        vm.stopPrank();
    }

    function test_pausedReverts() public {
        trader.setPaused(true);
        vm.prank(agent);
        vm.expectRevert(AgentTrader.TraderPaused.selector);
        trader.executeSwap(address(tokenA), 10 ether, 0);
    }

    function test_revokedReverts() public {
        trader.revokeAgent();
        vm.prank(agent);
        vm.expectRevert(AgentTrader.NotAgent.selector);
        trader.executeSwap(address(tokenA), 10 ether, 0);
    }

    function test_ownerWithdraw() public {
        uint256 before = tokenA.balanceOf(address(this));
        trader.withdraw(IERC20(address(tokenA)), 250 ether);
        assertEq(tokenA.balanceOf(address(this)) - before, 250 ether);
    }
}
