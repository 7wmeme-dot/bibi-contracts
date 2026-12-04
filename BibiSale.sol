// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "./vendor/openzeppelin/token/ERC20/IERC20.sol";
import {SafeERC20} from "./vendor/openzeppelin/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "./vendor/openzeppelin/utils/ReentrancyGuard.sol";
import {IPancakePair, PancakeMath} from "./interfaces/IPancake.sol";
import {BibiToken} from "./BibiToken.sol";

interface IAgentRegistry {
    function ownerOf(uint256 tokenId) external view returns (address);
    function handleOf(address owner) external view returns (string memory);
}

interface IWrappedBNB {
    function deposit() external payable;
    function withdraw(uint256 amount) external;
}

/// @title BibiSale
/// @notice bibi 铸造盘：70% 进池、20% 推荐/营销、10% 回购烧（开池前 10% 进营销）；
///         第 10,000 份开池；开盘价 4e-11；托底：池价跌破开盘价时每 10 分钟烧池币 10%；
///         推荐：前 1,500 个有效邀请人继续吃，1,501 起归营销；自己 mint 给上线；pauser 只停 mint。
contract BibiSale is ReentrancyGuard {
    using SafeERC20 for IERC20;

    uint256 public constant TOTAL_SHARES = 4_440_000;
    uint256 public constant MAX_SUPPLY = 444_000_000_000_000 ether;
    uint256 public constant PROD_BASE_PRICE = 0.002 ether;
    uint256 public constant USER_SHARE = 50_000_000 ether;
    uint256 public constant POOL_SHARE = 35_000_000 ether;

    uint256 public constant POOL_BPS = 7_000;
    uint256 public constant REWARD_BPS = 2_000;
    uint256 public constant BUYBACK_BPS = 1_000;
    uint256 public constant TAX_SWAP_BPS = 10;

    uint256 public constant BASE_PER_ID = 10;
    uint256 public constant MAX_PER_TX = 10;
    uint256 public constant INVITE_DIV = 2;

    uint256 public constant REF_BPS_BASE = 300;    // 3%
    uint256 public constant REF_BPS_SILVER = 500;  // 5%
    uint256 public constant REF_BPS_GOLD = 1_000;  // 10%
    uint256 public constant REF_BPS_PLATINUM = 1_500; // 15%
    uint256 public constant SILVER_AT = 10;
    uint256 public constant GOLD_AT = 500;
    uint256 public constant PLATINUM_AT = 1_000;
    uint256 public constant MAX_EARNING_INVITES = 1_500;

    uint256 public constant BURN_PCT_BPS = 1_000; // 10%
    uint256 public constant BURN_INTERVAL = 10 minutes;
    uint256 public constant POOL_FLOOR_BPS = 5_000; // 流通量 50%
    uint256 public constant REBATE_GAS = 50_000;

    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    BibiToken public immutable token;
    IPancakePair public immutable pair;
    address public immutable wbnb;
    IAgentRegistry public immutable registrar;
    address public immutable marketing;
    address public immutable pauser;
    uint256 public immutable swapFeeBps;

    uint256 public immutable openAt;
    uint256 public immutable basePrice;
    uint256 public immutable openBnb;
    uint256 public immutable openTokens;
    bool private immutable _bnbIs0;

    uint256 public totalMinted;
    uint256 public totalPaid;
    bool public paused;
    uint256 public pendingBnb;
    uint256 public pendingTokens;
    uint256 public openedTime;
    uint256 public lastTaxSwapBlock;
    uint256 public openPrice;
    uint256 public lastBurnTime;

    mapping(uint256 => uint256) public mintedCount;
    mapping(uint256 => uint256) public extraQuota;
    mapping(address => bool) public paidOnce;
    mapping(address => address) public referrerOf;
    mapping(address => uint256) public referrerIdOf;
    mapping(address => uint256) public inviteShares;
    mapping(address => uint256) public quotaCredited;
    mapping(address => bool) public inviteCounted;
    mapping(address => bool) public earningInvitee;
    mapping(address => uint256) public validInvites;
    mapping(address => uint256) public owedOf;
    uint256 public totalOwed;

    event PausedSet(bool paused);
    event Minted(address indexed minter, uint256 indexed agentTokenId, uint256 firstSerial, uint256 shares, uint256 paid, address indexed referrer, uint256 referrerPaid, uint256 marketingPaid);
    event ReferralBound(address indexed invitee, address indexed referrer, uint256 indexed referrerId);
    event InviteQuota(address indexed referrer, address indexed invitee, uint256 quotaAdded, uint256 totalQuota);
    event LevelUp(address indexed referrer, uint256 level, uint256 validInvites);
    event Opened(uint256 bnbIn, uint256 tokensIn, uint256 lp, uint256 openPrice);
    event PoolBurned(uint256 amount, uint256 newPrice);
    event TaxSwapped(uint256 tokensIn, uint256 bnbOut);
    event TaxSwapFailed(bytes reason);
    event OwedClaimed(address indexed user, uint256 amount);
    event PayoutOwed(address indexed to, uint256 amount);

    error NotPauser();
    error Paused();
    error BadShares();
    error SoldOut();
    error NoAgent();
    error Quota();
    error OverMaxCost();
    error BadPayment();
    error RefundFailed();
    error PayoutFailed();
    error NothingToSwap();
    error SwappedThisBlock();
    error ZeroAddress();
    error CannotOpenEarly();
    error NothingOwed();
    error BadConfig();
    error Expired();
    error MinTokens();
    error BurnTooSoon();
    error PriceNotBelow();
    error NothingToBurn();
    error OnlySelf();

    struct Config {
        address token;
        address registrar;
        address marketing;
        address wbnb;
        uint256 swapFeeBps;
        uint256 priceDiv;   // 生产 1
        uint256 openAt_;    // 生产 10,000；测试可调小
    }

    constructor(Config memory c) {
        if (c.token == address(0) || c.registrar == address(0) || c.marketing == address(0) || c.wbnb == address(0)) revert ZeroAddress();
        if (c.swapFeeBps >= 10_000) revert BadConfig();
        token = BibiToken(c.token);
        if (token.wbnb() != c.wbnb) revert BadPayment();
        pair = IPancakePair(token.pair());
        wbnb = c.wbnb;
        registrar = IAgentRegistry(c.registrar);
        marketing = c.marketing;
        pauser = msg.sender;
        swapFeeBps = c.swapFeeBps;
        if (c.priceDiv == 0 || PROD_BASE_PRICE % c.priceDiv != 0 || (PROD_BASE_PRICE / c.priceDiv) % 100 != 0) {
            revert BadConfig();
        }
        uint256 perSharePool = (PROD_BASE_PRICE * POOL_BPS) / 10_000;
        if (perSharePool % c.priceDiv != 0) revert BadConfig();
        if (c.openAt_ == 0 || c.openAt_ > 10_000) revert BadConfig();
        basePrice = PROD_BASE_PRICE / c.priceDiv;
        openAt = c.openAt_;
        openBnb = (perSharePool / c.priceDiv) * c.openAt_;
        openTokens = c.openAt_ * POOL_SHARE;
        paused = true;
        _bnbIs0 = pair.token0() == c.wbnb;
    }

    receive() external payable {
        if (msg.sender != wbnb) revert BadPayment();
    }

    // ---------------------------------------------------------------------
    // 视图
    // ---------------------------------------------------------------------

    function priceUnits(uint256 n) public pure returns (uint256) {
        if (n <= 10_000) return 100;
        if (n <= 20_000) return 110 + 10 * ((n - 10_001) / 1_000);
        if (n <= 100_000) return 210 + 2 * ((n - 20_001) / 1_000);
        if (n <= 1_000_000) return 370 + 2 * ((n - 100_001) / 10_000);
        return (5_500 + 15 * ((n - 1_000_001) / 20_000) + 5) / 10;
    }

    function costOf(uint256 shares) public view returns (uint256 cost) {
        uint256 n = totalMinted;
        for (uint256 i; i < shares; i++) cost += priceUnits(n + 1 + i) * basePrice / 100;
    }

    function quotaOf(uint256 id) public view returns (uint256) {
        return BASE_PER_ID + extraQuota[id];
    }

    function opened() public view returns (bool) {
        return openedTime != 0;
    }

    function reserves() public view returns (uint256 rBnb, uint256 rToken) {
        (uint112 r0, uint112 r1,) = pair.getReserves();
        (rBnb, rToken) = _bnbIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
    }

    function circulating() public view returns (uint256) {
        return token.totalSupply() - token.balanceOf(address(pair)) - token.balanceOf(DEAD)
            - token.balanceOf(address(this)) - token.balanceOf(address(token.distributor()));
    }

    function levelOf(address who) public view returns (uint256) {
        uint256 n = validInvites[who];
        if (n >= PLATINUM_AT) return 3;
        if (n >= GOLD_AT) return 2;
        if (n >= SILVER_AT) return 1;
        return 0;
    }

    function rebateBpsOf(address who) public view returns (uint256) {
        uint256 l = levelOf(who);
        if (l == 3) return REF_BPS_PLATINUM;
        if (l == 2) return REF_BPS_GOLD;
        if (l == 1) return REF_BPS_SILVER;
        return REF_BPS_BASE;
    }

    // ---------------------------------------------------------------------
    // 暂停：只停 mint
    // ---------------------------------------------------------------------

    modifier onlyPauser() {
        if (msg.sender != pauser) revert NotPauser();
        _;
    }

    function pause() external onlyPauser {
        paused = true;
        emit PausedSet(true);
    }

    function unpause() external onlyPauser {
        paused = false;
        emit PausedSet(false);
    }

    // ---------------------------------------------------------------------
    // Agent ID
    // ---------------------------------------------------------------------

    function _agent(address from) internal view returns (uint256 id, bool ok) {
        try registrar.handleOf(from) returns (string memory handle) {
            if (bytes(handle).length == 0) return (0, false);
            id = uint256(keccak256(bytes(handle)));
            try registrar.ownerOf(id) returns (address owner) {
                ok = owner == from;
            } catch {
                ok = false;
            }
        } catch {
            ok = false;
        }
    }

    // ---------------------------------------------------------------------
    // 铸造
    // ---------------------------------------------------------------------

    struct Pool {
        uint256 u;
        uint256 t;
        uint256 circ;
        uint256 supply;
        uint256 addU;
        uint256 addT;
        uint256 userT;
        uint256 buybackBnb;
    }

    function mint(uint256 shares, address referrer, uint256 maxCost, uint256 minTokens, uint256 deadline)
        external
        payable
        nonReentrant
    {
        uint256 id = _check(shares, deadline);
        uint256 cost = costOf(shares);
        if (cost > maxCost) revert OverMaxCost();
        if (msg.value < cost) revert BadPayment();
        _mintShares(id, shares, cost, referrer, minTokens);
        uint256 refund = msg.value - cost;
        if (refund > 0) {
            (bool ok,) = msg.sender.call{value: refund}("");
            if (!ok) revert RefundFailed();
        }
    }

    function _check(uint256 shares, uint256 deadline) private view returns (uint256 id) {
        if (paused) revert Paused();
        if (block.timestamp > deadline) revert Expired();
        if (shares == 0 || shares > MAX_PER_TX) revert BadShares();
        if (totalMinted + shares > TOTAL_SHARES) revert SoldOut();
        bool ok;
        (id, ok) = _agent(msg.sender);
        if (!ok) revert NoAgent();
        if (mintedCount[id] + shares > quotaOf(id)) revert Quota();
    }

    function _isEarning(address invitee) private view returns (bool) {
        if (inviteShares[invitee] < SILVER_AT) return true;
        return earningInvitee[invitee];
    }

    function _mintShares(uint256 id, uint256 shares, uint256 cost, address referrer, uint256 minTokens) private {
        mintedCount[id] += shares;

        if (!paidOnce[msg.sender]) {
            paidOnce[msg.sender] = true;
            if (referrer != address(0) && referrer != msg.sender && paidOnce[referrer]) {
                (uint256 rid, bool ok) = _agent(referrer);
                if (ok) {
                    referrerOf[msg.sender] = referrer;
                    referrerIdOf[msg.sender] = rid;
                    emit ReferralBound(msg.sender, referrer, rid);
                }
            }
        }

        address ref = referrerOf[msg.sender];
        bool earning = ref != address(0) && _isEarning(msg.sender);
        uint256 refBps = earning ? rebateBpsOf(ref) : 0;

        bool live = opened();
        uint256 first = totalMinted + 1;
        uint256 refTotal;
        uint256 mktTotal;
        uint256 userTotal;
        Pool memory p;
        if (live) _loadPool(p);

        for (uint256 n = first; n < first + shares; n++) {
            uint256 pay = priceUnits(n) * basePrice / 100;
            uint256 refCut = pay * refBps / 10_000;
            uint256 mktCut = pay * (REWARD_BPS - refBps) / 10_000;
            refTotal += refCut;
            mktTotal += mktCut;
            totalPaid += pay;

            if (!live) {
                uint256 poolCut = pay * POOL_BPS / 10_000;
                uint256 extraMkt = pay * BUYBACK_BPS / 10_000;
                pendingBnb += poolCut;
                pendingTokens += POOL_SHARE;
                mktTotal += extraMkt;
                IWrappedBNB(wbnb).deposit{value: poolCut}();
                token.mint(address(this), POOL_SHARE);
                p.userT += USER_SHARE;
                if (n == openAt) {
                    token.mint(msg.sender, p.userT);
                    userTotal += p.userT;
                    p.userT = 0;
                    if (pendingBnb != openBnb || pendingTokens != openTokens) revert BadPayment();
                    _open(openBnb, openTokens);
                    live = true;
                    _loadPool(p);
                }
            } else {
                uint256 poolCut = pay * POOL_BPS / 10_000;
                uint256 buyback = pay * BUYBACK_BPS / 10_000;
                IWrappedBNB(wbnb).deposit{value: poolCut}();
                uint256 userT = pay * p.t / p.u;
                uint256 lpT = (poolCut * p.t + p.u - 1) / p.u;
                p.supply += userT + lpT;
                if (p.supply > MAX_SUPPLY) revert SoldOut();
                p.userT += userT;
                p.circ += userT;
                p.u += poolCut;
                p.t += lpT;
                p.addU += poolCut;
                p.addT += lpT;
                p.buybackBnb += buyback;
            }
        }
        totalMinted = first + shares - 1;

        if (p.userT > 0) {
            token.mint(msg.sender, p.userT);
            userTotal += p.userT;
        }
        if (userTotal < minTokens) revert MinTokens();
        if (live && p.addU > 0) _settle(p);
        if (live && p.buybackBnb > 0) _buyback(p.buybackBnb);

        _payOrOwe(ref, refTotal);
        _payOrOwe(marketing, mktTotal);

        if (ref != address(0)) {
            uint256 rid = referrerIdOf[msg.sender];
            uint256 newShares = inviteShares[msg.sender] + shares;
            inviteShares[msg.sender] = newShares;

            if (earning) {
                uint256 newPairs = newShares / INVITE_DIV;
                uint256 prevPairs = quotaCredited[msg.sender];
                if (newPairs > prevPairs) {
                    extraQuota[rid] += newPairs - prevPairs;
                    quotaCredited[msg.sender] = newPairs;
                    emit InviteQuota(ref, msg.sender, newPairs - prevPairs, quotaOf(rid));
                }
            }

            if (!inviteCounted[msg.sender] && newShares >= SILVER_AT) {
                inviteCounted[msg.sender] = true;
                uint256 n = ++validInvites[ref];
                if (n <= MAX_EARNING_INVITES) {
                    earningInvitee[msg.sender] = true;
                }
                if (n == SILVER_AT || n == GOLD_AT || n == PLATINUM_AT) {
                    emit LevelUp(ref, n >= PLATINUM_AT ? 3 : (n >= GOLD_AT ? 2 : 1), n);
                }
            }
        }

        emit Minted(msg.sender, id, first, shares, cost, ref, refTotal, mktTotal);

        if (live && lastTaxSwapBlock != block.number && token.balanceOf(address(this)) > 0) {
            try this.swapTaxSelf() {} catch (bytes memory why) {
                emit TaxSwapFailed(why);
            }
        }
    }

    function _loadPool(Pool memory p) private view {
        (p.u, p.t) = reserves();
        p.circ = circulating();
        p.supply = token.totalSupply();
    }

    function _settle(Pool memory p) private {
        IERC20(wbnb).safeTransfer(address(pair), p.addU);
        token.mint(address(pair), p.addT);
        pair.mint(DEAD);
        pair.sync();
    }

    /// @notice 10% 回购：用买 bibi，买入的 98% 打进黑洞；2% 买税（1% 营销 + 1% 烧）由 token 收。
    function _buyback(uint256 bnbIn) private {
        IWrappedBNB(wbnb).deposit{value: bnbIn}();
        (uint256 u, uint256 t) = reserves();
        uint256 expected = PancakeMath.amountOut(bnbIn, u, t, swapFeeBps);
        uint256 minOut = expected * 95 / 100;
        uint256 before = token.balanceOf(address(this));
        IERC20(wbnb).safeTransfer(address(pair), bnbIn);
        _swapOn(pair, wbnb, address(this), minOut);
        uint256 received = token.balanceOf(address(this)) - before; // 99% of out (98% + 1% marketing)
        uint256 burnAmt = received * 98 / 99;
        IERC20(address(token)).safeTransfer(DEAD, burnAmt);
    }

    function _open(uint256 bnbIn, uint256 tokensIn) private {
        pendingBnb = 0;
        pendingTokens = 0;
        IERC20(wbnb).safeTransfer(address(pair), bnbIn);
        IERC20(address(token)).safeTransfer(address(pair), tokensIn);
        uint256 lp = pair.mint(DEAD);
        token.enableTrading();
        pair.sync();
        openedTime = block.timestamp;
        (uint256 u, uint256 t) = reserves();
        openPrice = u * 1e18 / t;
        lastBurnTime = block.timestamp;
        emit Opened(bnbIn, tokensIn, lp, openPrice);
    }

    // ---------------------------------------------------------------------
    // 托底：池价 < 开盘价，每 10 分钟烧池币 10%
    // ---------------------------------------------------------------------

    function burnSupport() external nonReentrant {
        if (block.timestamp < lastBurnTime + BURN_INTERVAL) revert BurnTooSoon();
        (uint256 u, uint256 t) = reserves();
        uint256 price = u * 1e18 / t;
        if (price >= openPrice) revert PriceNotBelow();
        uint256 targetT = u * 1e18 / openPrice;
        uint256 floorT = circulating() * POOL_FLOOR_BPS / 10_000;
        uint256 next = t * (10_000 - BURN_PCT_BPS) / 10_000;
        if (next < targetT) next = targetT;
        if (next < floorT) next = floorT;
        if (next >= t) revert NothingToBurn();
        uint256 burn = t - next;
        token.burnFromPair(burn);
        pair.sync();
        lastBurnTime = block.timestamp;
        (uint256 u2, uint256 t2) = reserves();
        emit PoolBurned(burn, u2 * 1e18 / t2);
    }

    // ---------------------------------------------------------------------
    // 税币兑换（营销）
    // ---------------------------------------------------------------------

    function _swapOn(IPancakePair lp, address tokenIn, address to, uint256 minOut) private {
        (uint112 r0, uint112 r1,) = lp.getReserves();
        bool inIs0 = lp.token0() == tokenIn;
        (uint256 rIn, uint256 rOut) = inIs0 ? (uint256(r0), uint256(r1)) : (uint256(r1), uint256(r0));
        uint256 actualIn = IERC20(tokenIn).balanceOf(address(lp)) - rIn;
        uint256 out = PancakeMath.amountOut(actualIn, rIn, rOut, swapFeeBps);
        if (out < minOut) revert BadPayment();
        (uint256 out0, uint256 out1) = inIs0 ? (uint256(0), out) : (out, uint256(0));
        lp.swap(out0, out1, to, "");
    }

    function swapTax() external nonReentrant {
        if (!opened()) revert CannotOpenEarly();
        if (lastTaxSwapBlock == block.number) revert SwappedThisBlock();
        _swapTax();
    }

    function swapTaxSelf() external {
        if (msg.sender != address(this)) revert OnlySelf();
        _swapTax();
    }

    function _swapTax() private {
        (, uint256 rToken) = reserves();
        uint256 amount = token.balanceOf(address(this));
        uint256 cap = rToken * TAX_SWAP_BPS / 10_000;
        if (amount > cap) amount = cap;
        if (amount == 0) revert NothingToSwap();
        lastTaxSwapBlock = block.number;
        IERC20(address(token)).safeTransfer(address(pair), amount);
        uint256 before = IERC20(wbnb).balanceOf(address(this));
        _swapOn(pair, address(token), address(this), 0);
        uint256 bnbOut = IERC20(wbnb).balanceOf(address(this)) - before;
        IWrappedBNB(wbnb).withdraw(bnbOut);
        _payOrOwe(marketing, bnbOut);
        emit TaxSwapped(amount, bnbOut);
    }

    // ---------------------------------------------------------------------
    // 付款与欠款
    // ---------------------------------------------------------------------

    function _payOrOwe(address to, uint256 amount) private {
        if (amount == 0) return;
        (bool ok,) = to.call{value: amount, gas: REBATE_GAS}("");
        if (!ok) {
            owedOf[to] += amount;
            totalOwed += amount;
            emit PayoutOwed(to, amount);
        }
    }

    function claimOwed() external nonReentrant {
        uint256 amount = owedOf[msg.sender];
        if (amount == 0) revert NothingOwed();
        owedOf[msg.sender] = 0;
        totalOwed -= amount;
        (bool ok,) = msg.sender.call{value: amount}("");
        if (!ok) revert PayoutFailed();
        emit OwedClaimed(msg.sender, amount);
    }
}
