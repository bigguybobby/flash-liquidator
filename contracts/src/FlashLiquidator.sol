// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

/// @title FlashLiquidator — Atomic liquidation of undercollateralized positions
interface IERC20 {
    function transferFrom(address, address, uint256) external returns (bool);
    function transfer(address, uint256) external returns (bool);
    function balanceOf(address) external view returns (uint256);
}

contract FlashLiquidator {
    struct Position {
        address owner;
        uint256 collateral;   // ETH collateral
        uint256 debt;         // token debt
        bool active;
    }

    IERC20 public immutable debtToken;
    address public admin;
    uint256 public liquidationThreshold; // e.g. 150 = 150%
    uint256 public liquidationBonus;     // e.g. 10 = 10%
    uint256 public ethPrice;             // price in debt token units (18 dec)
    uint256 public positionCount;
    mapping(uint256 => Position) public positions;
    uint256 public totalCollateral;
    uint256 public totalDebt;

    event PositionOpened(uint256 indexed id, address indexed owner, uint256 collateral, uint256 debt);
    event PositionClosed(uint256 indexed id);
    event Liquidated(uint256 indexed id, address indexed liquidator, uint256 collateralSeized, uint256 debtRepaid);
    event PriceUpdated(uint256 newPrice);

    modifier onlyAdmin() { require(msg.sender == admin, "not admin"); _; }

    constructor(address _debtToken, uint256 _threshold, uint256 _bonus, uint256 _price) {
        require(_debtToken != address(0), "zero token");
        require(_threshold >= 110, "threshold too low");
        require(_bonus <= 50, "bonus too high");
        require(_price > 0, "zero price");
        debtToken = IERC20(_debtToken);
        liquidationThreshold = _threshold;
        liquidationBonus = _bonus;
        ethPrice = _price;
        admin = msg.sender;
    }

    function openPosition(uint256 _debt) external payable {
        require(msg.value > 0, "no collateral");
        require(_debt > 0, "no debt");
        uint256 collValue = (msg.value * ethPrice) / 1e18;
        require((collValue * 100) / _debt >= liquidationThreshold, "undercollateralized");

        uint256 id = positionCount++;
        positions[id] = Position(msg.sender, msg.value, _debt, true);
        totalCollateral += msg.value;
        totalDebt += _debt;

        require(debtToken.transfer(msg.sender, _debt), "debt transfer failed");
        emit PositionOpened(id, msg.sender, msg.value, _debt);
    }

    function closePosition(uint256 _id) external {
        Position storage p = positions[_id];
        require(p.active, "not active");
        require(msg.sender == p.owner, "not owner");
        require(debtToken.transferFrom(msg.sender, address(this), p.debt), "repay failed");

        p.active = false;
        totalCollateral -= p.collateral;
        totalDebt -= p.debt;

        (bool ok,) = p.owner.call{value: p.collateral}("");
        require(ok, "ETH return failed");
        emit PositionClosed(_id);
    }

    function liquidate(uint256 _id) external {
        Position storage p = positions[_id];
        require(p.active, "not active");

        uint256 collValue = (p.collateral * ethPrice) / 1e18;
        uint256 ratio = (collValue * 100) / p.debt;
        require(ratio < liquidationThreshold, "not liquidatable");

        require(debtToken.transferFrom(msg.sender, address(this), p.debt), "repay failed");

        uint256 bonusCollateral = (p.collateral * (100 + liquidationBonus)) / 100;
        uint256 seize = bonusCollateral > p.collateral ? p.collateral : bonusCollateral;

        p.active = false;
        totalCollateral -= p.collateral;
        totalDebt -= p.debt;

        (bool ok,) = msg.sender.call{value: seize}("");
        require(ok, "seize failed");

        uint256 remainder = p.collateral - seize;
        if (remainder > 0) {
            (bool ok2,) = p.owner.call{value: remainder}("");
            require(ok2, "remainder failed");
        }
        emit Liquidated(_id, msg.sender, seize, p.debt);
    }

    function setPrice(uint256 _price) external onlyAdmin {
        require(_price > 0, "zero price");
        ethPrice = _price;
        emit PriceUpdated(_price);
    }

    function isLiquidatable(uint256 _id) external view returns (bool) {
        Position storage p = positions[_id];
        if (!p.active) return false;
        uint256 collValue = (p.collateral * ethPrice) / 1e18;
        return (collValue * 100) / p.debt < liquidationThreshold;
    }

    function getHealthFactor(uint256 _id) external view returns (uint256) {
        Position storage p = positions[_id];
        if (!p.active || p.debt == 0) return type(uint256).max;
        uint256 collValue = (p.collateral * ethPrice) / 1e18;
        return (collValue * 100) / p.debt;
    }
}
