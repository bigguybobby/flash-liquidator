// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "forge-std/Test.sol";
import "../src/FlashLiquidator.sol";

contract MockDebt {
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;
    function mint(address to, uint256 a) external { balanceOf[to] += a; }
    function approve(address s, uint256 a) external returns (bool) { allowance[msg.sender][s] = a; return true; }
    function transfer(address to, uint256 a) external returns (bool) {
        require(balanceOf[msg.sender] >= a); balanceOf[msg.sender] -= a; balanceOf[to] += a; return true;
    }
    function transferFrom(address f, address t, uint256 a) external returns (bool) {
        require(balanceOf[f] >= a && allowance[f][msg.sender] >= a);
        allowance[f][msg.sender] -= a; balanceOf[f] -= a; balanceOf[t] += a; return true;
    }
}

contract FlashLiquidatorTest is Test {
    FlashLiquidator fl;
    MockDebt debt;
    address alice = makeAddr("alice");
    address liquidator = makeAddr("liquidator");

    // ETH price = 2000 tokens per ETH
    uint256 constant PRICE = 2000e18;

    function setUp() public {
        debt = new MockDebt();
        fl = new FlashLiquidator(address(debt), 150, 10, PRICE);
        // Fund contract with debt tokens for lending
        debt.mint(address(fl), 1_000_000e18);
        vm.deal(alice, 100 ether);
        vm.deal(liquidator, 100 ether);
    }

    // ─── Constructor ─────────────────────────────────────────────────
    function test_constructor() public view { assertEq(fl.ethPrice(), PRICE); assertEq(fl.liquidationThreshold(), 150); }
    function test_constructor_zeroToken() public { vm.expectRevert("zero token"); new FlashLiquidator(address(0), 150, 10, PRICE); }
    function test_constructor_lowThreshold() public { vm.expectRevert("threshold too low"); new FlashLiquidator(address(debt), 100, 10, PRICE); }
    function test_constructor_highBonus() public { vm.expectRevert("bonus too high"); new FlashLiquidator(address(debt), 150, 51, PRICE); }
    function test_constructor_zeroPrice() public { vm.expectRevert("zero price"); new FlashLiquidator(address(debt), 150, 10, 0); }

    // ─── Open Position ───────────────────────────────────────────────
    function test_openPosition() public {
        // 1 ETH = 2000 tokens, borrow 1000 = 200% ratio (>150)
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        assertEq(fl.positionCount(), 1);
        assertEq(fl.totalCollateral(), 1 ether);
        assertEq(debt.balanceOf(alice), 1000e18);
    }

    function test_open_noCollateral() public { vm.prank(alice); vm.expectRevert("no collateral"); fl.openPosition(1000e18); }
    function test_open_noDebt() public { vm.prank(alice); vm.expectRevert("no debt"); fl.openPosition{value: 1 ether}(0); }
    function test_open_undercollateralized() public {
        // 1 ETH = 2000, borrow 1400 = 142% < 150%
        vm.prank(alice); vm.expectRevert("undercollateralized"); fl.openPosition{value: 1 ether}(1400e18);
    }

    // ─── Close Position ──────────────────────────────────────────────
    function test_closePosition() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        vm.startPrank(alice);
        debt.approve(address(fl), 1000e18);
        fl.closePosition(0);
        vm.stopPrank();
        assertEq(fl.totalCollateral(), 0);
    }

    function test_close_notOwner() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        vm.prank(liquidator); vm.expectRevert("not owner"); fl.closePosition(0);
    }

    function test_close_notActive() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        vm.startPrank(alice); debt.approve(address(fl), 1000e18); fl.closePosition(0); vm.stopPrank();
        vm.prank(alice); vm.expectRevert("not active"); fl.closePosition(0);
    }

    // ─── Liquidation ─────────────────────────────────────────────────
    function test_liquidate() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        // Price drops: 1 ETH = 1400 tokens → ratio = 140% < 150%
        fl.setPrice(1400e18);
        assertTrue(fl.isLiquidatable(0));

        debt.mint(liquidator, 1000e18);
        vm.startPrank(liquidator);
        debt.approve(address(fl), 1000e18);
        uint256 balBefore = liquidator.balance;
        fl.liquidate(0);
        vm.stopPrank();
        assertTrue(liquidator.balance > balBefore);
    }

    function test_liquidate_notLiquidatable() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        debt.mint(liquidator, 1000e18);
        vm.startPrank(liquidator);
        debt.approve(address(fl), 1000e18);
        vm.expectRevert("not liquidatable");
        fl.liquidate(0);
        vm.stopPrank();
    }

    function test_liquidate_notActive() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        vm.startPrank(alice); debt.approve(address(fl), 1000e18); fl.closePosition(0); vm.stopPrank();
        vm.prank(liquidator); vm.expectRevert("not active"); fl.liquidate(0);
    }

    // ─── Admin ───────────────────────────────────────────────────────
    function test_setPrice() public { fl.setPrice(3000e18); assertEq(fl.ethPrice(), 3000e18); }
    function test_setPrice_zero() public { vm.expectRevert("zero price"); fl.setPrice(0); }
    function test_setPrice_notAdmin() public { vm.prank(alice); vm.expectRevert("not admin"); fl.setPrice(1000e18); }

    // ─── Views ───────────────────────────────────────────────────────
    function test_healthFactor() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        assertEq(fl.getHealthFactor(0), 200); // 2000/1000 * 100
    }

    function test_healthFactor_inactive() public view { assertEq(fl.getHealthFactor(0), type(uint256).max); }

    function test_isLiquidatable_false() public {
        vm.prank(alice); fl.openPosition{value: 1 ether}(1000e18);
        assertFalse(fl.isLiquidatable(0));
    }

    function test_isLiquidatable_inactive() public view { assertFalse(fl.isLiquidatable(0)); }

    receive() external payable {}
}
