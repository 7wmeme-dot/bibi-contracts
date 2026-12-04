// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC20} from "./vendor/openzeppelin/token/ERC20/ERC20.sol";
import {IPancakeFactory} from "./interfaces/IPancake.sol";

/// @title BibiToken
/// @notice bibi：买 1% 营销 + 1% 烧；卖 1% 分红 + 1% 营销；mint/互转 0 税。
///         minter 固定为 BibiSale；分红合约固定；无 owner；无增发入口。
contract BibiToken is ERC20 {
    uint256 public constant MAX_SUPPLY = 444_000_000_000_000 ether;
    uint256 public constant BUY_MKT_BPS = 100;   // 1% 营销
    uint256 public constant BUY_BURN_BPS = 100;  // 1% 烧
    uint256 public constant SELL_DIV_BPS = 100;  // 1% 分红
    uint256 public constant SELL_MKT_BPS = 100;  // 1% 营销
    uint256 private constant PROBE_GAS = 20_000;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    address public immutable wbnb;
    address public immutable pair;
    address public immutable poolManager;
    address public immutable infinityVault;

    address public deployer;
    address public minter;
    address public distributor;
    bool public tradingEnabled;

    mapping(address => uint256) public lastBuyTime;

    event TradingEnabled(uint256 at);
    event Initialized(address minter, address distributor);

    error NotDeployer();
    error NotMinter();
    error AlreadyInitialized();
    error ZeroAddress();
    error TransfersClosed();
    error PoolRejected();
    error SupplyCap();

    constructor(
        string memory name_,
        string memory symbol_,
        address wbnb_,
        address factory_,
        address poolManager_,
        address infinityVault_
    ) ERC20(name_, symbol_) {
        if (wbnb_ == address(0) || factory_ == address(0)) revert ZeroAddress();
        wbnb = wbnb_;
        poolManager = poolManager_;
        infinityVault = infinityVault_;
        pair = IPancakeFactory(factory_).createPair(address(this), wbnb_);
        deployer = msg.sender;
    }

    /// @notice 只调一次：设 minter（BibiSale）和分红合约，然后 deployer 置零。
    function initialize(address minter_, address distributor_) external {
        if (msg.sender != deployer) revert NotDeployer();
        if (minter != address(0)) revert AlreadyInitialized();
        if (minter_ == address(0) || distributor_ == address(0)) revert ZeroAddress();
        minter = minter_;
        distributor = distributor_;
        deployer = address(0);
        emit Initialized(minter_, distributor_);
    }

    modifier onlyMinter() {
        if (msg.sender != minter) revert NotMinter();
        _;
    }

    function mint(address to, uint256 amount) external onlyMinter {
        if (totalSupply() + amount > MAX_SUPPLY) revert SupplyCap();
        _mint(to, amount);
    }

    function enableTrading() external onlyMinter {
        if (tradingEnabled) return;
        tradingEnabled = true;
        emit TradingEnabled(block.timestamp);
    }

    function burnFromPair(uint256 amount) external onlyMinter {
        super._update(pair, DEAD, amount);
    }

    function rejects(address to) public view returns (bool) {
        if (to == pair) return false;
        if (to == poolManager || to == infinityVault) return true;
        return _isOtherPair(to);
    }

    function _isOtherPair(address a) private view returns (bool) {
        uint256 size = a.code.length;
        if (size == 0) return false;
        if (size == 23) {
            bytes memory code = a.code;
            if (code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00) return false;
        }
        address t0 = _probe(a, 0x0dfe1681);
        if (t0 == address(this)) return _probe(a, 0xd21220a7) != address(0);
        if (t0 == address(0)) return false;
        return _probe(a, 0xd21220a7) == address(this);
    }

    function _probe(address a, bytes4 selector) private view returns (address out) {
        (bool ok, bytes memory data) = a.staticcall{gas: PROBE_GAS}(abi.encodeWithSelector(selector));
        if (!ok || data.length != 32) return address(0);
        uint256 word = abi.decode(data, (uint256));
        if (word >> 160 != 0) return address(0);
        out = address(uint160(word));
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from == address(0)) {
            super._update(from, to, value);
            if (to != pair && to != minter && to != distributor && to != DEAD) {
                lastBuyTime[to] = block.timestamp;
            }
            return;
        }
        address m = minter;
        if (!tradingEnabled) {
            if (from != m) revert TransfersClosed();
            super._update(from, to, value);
            return;
        }
        if (rejects(to)) revert PoolRejected();

        if (from == pair) {
            // 买入：1% 营销 + 1% 烧，买家拿 98%
            uint256 mkt = (value * BUY_MKT_BPS) / 10_000;
            uint256 burn = (value * BUY_BURN_BPS) / 10_000;
            super._update(from, m, mkt);
            super._update(from, DEAD, burn);
            super._update(from, to, value - mkt - burn);
            if (to != m && to != DEAD && to != distributor && to != pair) {
                lastBuyTime[to] = block.timestamp;
            }
            return;
        }
        if (to == pair) {
            // 卖出：Sale 的税币兑换和分红合约的换 BNB 免税
            if (from == m || from == distributor) {
                super._update(from, to, value);
                return;
            }
            uint256 div = (value * SELL_DIV_BPS) / 10_000;
            uint256 mkt = (value * SELL_MKT_BPS) / 10_000;
            super._update(from, distributor, div);
            super._update(from, m, mkt);
            super._update(from, to, value - div - mkt);
            return;
        }
        super._update(from, to, value);
        if (to != pair && to != m && to != distributor && to != DEAD) {
            lastBuyTime[to] = block.timestamp;
        }
    }
}
