// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {Test} from "forge-std/Test.sol";
import {PoolId} from "@uniswap/v4-core/src/types/PoolId.sol";
import {Currency} from "@uniswap/v4-core/src/types/Currency.sol";
import {DoninkBase} from "./Base.t.sol";
import {IHookPlugin} from "../src/interfaces/IHookPlugin.sol";
import {DoninkCharityVault} from "../src/DoninkCharityVault.sol";
import {DoninkCharityHook} from "../src/DoninkCharityHook.sol";
import {DoninkTestToken, MockHookC, MockPoolManager} from "./mocks/Mocks.sol";

struct Pool {
    MockHookC hookC;
    PoolId id;
    address quote;
    address target;
}

/// @notice Drives plugin and vault together: swaps on two hooks settled in claims, forwards, donations, genuine and
///         hijacked binds, cancellations, revocations, pauses, time and payouts, all in random order. It keeps its own
///         record of what should be true and raises a flag the moment a payout breaks a rule.
contract SystemHandler is Test {
    DoninkCharityVault internal vault;
    DoninkCharityHook internal hook;
    MockPoolManager internal pm;
    DoninkTestToken internal usdg;
    address internal admin;
    address internal aark;
    address internal endaoment;
    uint256 internal swapGas;

    address public constant GENUINE = address(0xC1A1);
    address public constant HIJACKER = address(0xBAD);

    Pool[] internal _pools;
    uint256[3] public ids; // direct, X profile 1, X profile 2

    // the handler's own record
    mapping(uint256 pool => uint256) public shareOf;
    mapping(uint256 pool => uint256) public payingSwaps;
    mapping(address currency => uint256) public shareTotal;
    mapping(address currency => uint256) public donated;
    mapping(uint256 xUser => address) public boundWallet;
    mapping(uint256 xUser => uint256) public boundAt;
    mapping(address to => mapping(address currency => uint256)) public paidTo;
    uint256 public payouts;
    string public violation;

    constructor(
        DoninkCharityVault vault_,
        DoninkCharityHook hook_,
        MockPoolManager pm_,
        DoninkTestToken usdg_,
        address admin_,
        address aark_,
        address endaoment_,
        uint256[3] memory ids_
    ) {
        (vault, hook, pm, usdg, admin, aark, endaoment) = (vault_, hook_, pm_, usdg_, admin_, aark_, endaoment_);
        ids = ids_;
        swapGas = hook_.AFTER_SWAP_GAS();
    }

    /// @dev Set-up only: the fixture adds four pools, then the fuzzer can add no more.
    function addPool(Pool calldata p) external {
        if (_pools.length < 4) _pools.push(p);
    }

    function pool(uint256 i) external view returns (Pool memory) {
        return _pools[i];
    }

    function _flag(bool ok, string memory what) internal {
        if (!ok && bytes(violation).length == 0) violation = what;
    }

    function _currency(uint256 seed) internal view returns (address) {
        return seed % 2 == 0 ? address(0) : address(usdg);
    }

    function swap(uint256 poolSeed, uint256 volume) external {
        uint256 i = poolSeed % _pools.length;
        Pool memory p = _pools[i];
        uint256 share = bound(volume, 0, 1e27) * 35 / 10_000;
        if (p.quote == address(0)) {
            vm.deal(address(this), share);
            pm.mintClaims{value: share}(address(p.hookC), p.quote, share);
        } else {
            usdg.mint(address(this), share);
            usdg.approve(address(pm), share);
            pm.mintClaims(address(p.hookC), p.quote, share);
        }
        IHookPlugin.AfterSwapCtx memory ctx;
        ctx.poolId = p.id;
        ctx.quote = Currency.wrap(p.quote);
        ctx.available = share;
        try p.hookC.afterSwap(address(hook), ctx, swapGas, 1, true) {
            shareOf[i] += share;
            shareTotal[p.quote] += share;
            if (share != 0) ++payingSwaps[i];
        } catch {
            _flag(false, "a valid swap reverted");
        }
    }

    function forward(uint256 campaignSeed, uint256 currencySeed, bool redeem) external {
        try vault.forward(ids[campaignSeed % 3], _currency(currencySeed), redeem) {}
        catch {
            _flag(false, "forward was blocked");
        }
    }

    /// @dev The direct charity turns the claims its wallet received into tokens through its campaign's receiver.
    function charityMovesItsClaims(uint256 currencySeed) external {
        uint256 id = uint256(uint160(_currency(currencySeed)));
        uint256 amount = pm.balanceOf(aark, id);
        address receiver = vault.campaign(ids[0]).receiver;
        vm.prank(aark);
        pm.transfer(receiver, id, amount);
    }

    function donate(uint256 campaignSeed, uint256 amount) external {
        amount = bound(amount, 1, 1e24);
        usdg.mint(address(this), amount);
        usdg.approve(address(vault), amount);
        bool paused = vault.intakePaused();
        try vault.donate(ids[campaignSeed % 3], address(usdg), amount) {
            donated[address(usdg)] += amount;
            _flag(!paused, "a donation passed the pause");
        } catch {}
    }

    function bindWallet(uint256 userSeed, bool hijack) external {
        uint256 user = 1 + userSeed % 2;
        address wallet = hijack ? HIJACKER : GENUINE;
        vm.prank(admin);
        try vault.bindClaimWallet(user, wallet) {
            _flag(boundWallet[user] == address(0), "a bind replaced another");
            boundWallet[user] = wallet;
            boundAt[user] = vm.getBlockTimestamp();
        } catch {}
    }

    function cancel(uint256 userSeed) external {
        uint256 user = 1 + userSeed % 2;
        vm.prank(admin);
        try vault.cancelPendingBind(user) {
            _flag(vm.getBlockTimestamp() < boundAt[user] + 48 hours, "a final bind was cancelled");
            boundWallet[user] = address(0);
            boundAt[user] = 0;
        } catch {}
    }

    function revokeAndPause(bool which, bool paused) external {
        vm.startPrank(admin);
        vault.setIntakePaused(paused);
        try vault.revokeCharity(which ? keccak256("EIN:23-2090486") : keccak256("DAF:endaoment")) {} catch {}
        vm.stopPrank();
    }

    function jump(uint256 by) external {
        vm.warp(vm.getBlockTimestamp() + bound(by, 1 hours, 20 days));
    }

    function _balances(address currency, address who) internal view returns (uint256) {
        return currency == address(0) ? who.balance : usdg.balanceOf(who);
    }

    /// @dev Tries one exit and checks who was paid, how much and whether it was allowed yet.
    function payout(uint256 campaignSeed, uint256 currencySeed, bool sweep) public {
        uint256 i = campaignSeed % 3;
        address currency = _currency(currencySeed);
        uint256 cid = ids[i];
        uint256 owed = vault.balanceOf(cid, currency);
        uint256 nowTs = vm.getBlockTimestamp();
        uint256 sunset = vault.campaign(cid).sunsetAt;
        address wallet = i == 0 ? address(0) : boundWallet[i];
        address to;
        bool allowed;
        bytes memory cd;
        if (i == 0) {
            (to, allowed, cd) = (aark, true, abi.encodeCall(vault.disburse, (cid, currency)));
        } else if (sweep) {
            allowed = nowTs >= sunset && (wallet == address(0) || boundAt[i] >= sunset);
            (to, cd) = (endaoment, abi.encodeCall(vault.sweepToFallback, (cid, currency)));
        } else {
            allowed = wallet != address(0) && nowTs >= boundAt[i] + 48 hours;
            (to, cd) = (wallet, abi.encodeCall(vault.withdraw, (cid, currency)));
        }
        uint256 before = _balances(currency, to);
        (bool ok,) = address(vault).call(cd);
        // exact both ways: nothing leaves early, and nothing due is ever refused
        _flag(ok == (allowed && owed != 0), ok ? "a payout broke its rule" : "a due payout was refused");
        if (ok) {
            _flag(_balances(currency, to) - before == owed, "the recipient did not get the whole balance");
            paidTo[to][currency] += owed;
            ++payouts;
        }
    }
}

contract DoninkSystemInvariantTest is DoninkBase {
    SystemHandler internal handler;
    MockHookC internal hookC2;
    address internal constant BANANA_LABS = 0x506AEC168001d147af25844cCa71d53ca8235C52;

    function setUp() public override {
        super.setUp();
        hookC2 = new MockHookC(pm);
        hookRegistry.setRegistered(address(hookC2), true);
        uint256[3] memory ids;
        address[3] memory targets;
        (ids[0],) = _openDirect();
        targets[0] = aark;
        (ids[1], targets[1]) = vault.openXCampaign(1, ENDAOMENT, 0);
        (ids[2], targets[2]) = vault.openXCampaign(2, ENDAOMENT, 180);
        handler = new SystemHandler(vault, hook, pm, usdg, admin, aark, endaoment, ids);
        // the same token and quote on both hooks, and both quotes
        _addPool(hookC, address(usdg), 1, ids[0], targets[0]);
        _addPool(hookC, NATIVE, 2, ids[1], targets[1]);
        _addPool(hookC2, address(usdg), 2, ids[1], targets[1]);
        _addPool(hookC2, NATIVE, 2, ids[2], targets[2]);
        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = SystemHandler.swap.selector;
        selectors[1] = SystemHandler.forward.selector;
        selectors[2] = SystemHandler.charityMovesItsClaims.selector;
        selectors[3] = SystemHandler.donate.selector;
        selectors[4] = SystemHandler.bindWallet.selector;
        selectors[5] = SystemHandler.cancel.selector;
        selectors[6] = SystemHandler.revokeAndPause.selector;
        selectors[7] = SystemHandler.jump.selector;
        selectors[8] = SystemHandler.payout.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    function _addPool(MockHookC h, address quote, uint8 mode, uint256 cid, address target) internal {
        IHookPlugin.LaunchCtx memory ctx = _launchCtx(h, launchToken, quote);
        h.launch(address(hook), ctx, _initData(mode, cid, target), LAUNCH_GAS);
        handler.addPool(Pool({hookC: h, id: ctx.poolId, quote: quote, target: target}));
    }

    function _held(address currency, address who) internal view returns (uint256) {
        return currency == NATIVE ? who.balance : usdg.balanceOf(who);
    }

    function _claimsOf(address currency, address who) internal view returns (uint256) {
        return pm.balanceOf(who, uint256(uint160(currency)));
    }

    function _currencies() internal view returns (address[2] memory) {
        return [NATIVE, address(usdg)];
    }

    /// @notice No payout, swap, forward, bind or cancel ever broke its rule: 48 hours, the sunset, the destination,
    ///         the whole balance, and nothing that was due refused.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 100
    function invariant_noRuleIsEverBroken() public view {
        assertEq(handler.violation(), "");
    }

    /// @notice 100% of every charity share, plus every donation, is on its way to a charity or already there. Nothing
    ///         is on hook C, the plugin, the registry admin or BananaLabs.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 100
    function invariant_theWholeCharityShareIsAccountedFor() public view {
        address[2] memory cs = _currencies();
        for (uint256 c = 0; c < 2; ++c) {
            address cur = cs[c];
            uint256 found = _claimsOf(cur, aark) + _held(cur, address(vault));
            for (uint256 i = 0; i < 3; ++i) {
                address receiver = vault.campaign(handler.ids(i)).receiver;
                found += _claimsOf(cur, receiver) + _held(cur, receiver);
            }
            found += _held(cur, aark) + _held(cur, endaoment) + _held(cur, handler.GENUINE())
            + _held(cur, handler.HIJACKER());
            assertEq(found, handler.shareTotal(cur) + handler.donated(cur), "a wei of the charity share is missing");

            address[4] memory never = [address(hook), address(hookC), admin, BANANA_LABS];
            for (uint256 k = 0; k < 4; ++k) {
                assertEq(_held(cur, never[k]) + _claimsOf(cur, never[k]), 0, "funds where none may be");
            }
        }
    }

    /// @notice The dashboard counters equal what was routed, pool by pool, and a pool's target never moves.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 100
    function invariant_countersMatchPerHookAndPool() public view {
        for (uint256 i = 0; i < 4; ++i) {
            Pool memory p = handler.pool(i);
            (uint256 routed, uint256 swaps) = hook.poolStats(address(p.hookC), p.id);
            assertEq(routed, handler.shareOf(i));
            assertEq(swaps, handler.payingSwaps(i));
            assertEq(hook.poolConfig(address(p.hookC), p.id).target, p.target);
        }
    }

    /// @notice Liabilities equal credited balances, holdings cover them, and the public payout records add up to
    ///         exactly what was paid.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 100
    function invariant_ledgersAndRecordsAgree() public view {
        address[2] memory cs = _currencies();
        uint256[2] memory owed;
        uint256 records;
        for (uint256 i = 0; i < 3; ++i) {
            uint256 cid = handler.ids(i);
            uint256[2] memory recorded;
            uint256 n = vault.payoutCount(cid);
            records += n;
            for (uint256 k = 0; k < n; ++k) {
                DoninkCharityVault.PayoutRecord memory r = vault.payoutAt(cid, k);
                recorded[r.currency == NATIVE ? 0 : 1] += r.amount;
                if (r.reason == vault.PAYOUT_DIRECT()) assertEq(r.to, aark);
                if (r.reason == vault.PAYOUT_FALLBACK()) assertEq(r.to, endaoment);
            }
            for (uint256 c = 0; c < 2; ++c) {
                uint256 credited = vault.totalCredited(cid, cs[c]);
                assertEq(vault.totalPaidOut(cid, cs[c]), recorded[c], "records != payouts");
                assertLe(recorded[c], credited, "paid more than credited");
                assertEq(vault.balanceOf(cid, cs[c]), credited - recorded[c]);
                owed[c] += credited - recorded[c];
            }
        }
        assertEq(records, handler.payouts());
        for (uint256 c = 0; c < 2; ++c) {
            assertEq(vault.totalLiabilities(cs[c]), owed[c]);
            assertEq(_held(cs[c], address(vault)), owed[c], "no stray funds in this run, so equal, not just covered");
        }
    }

    /// @dev No stuck funds: whatever state a sequence ends in, once time has passed anyone can empty everything, even
    ///      with intake paused and the charities revoked.
    function afterInvariant() public {
        vm.warp(vm.getBlockTimestamp() + 200 days);
        address[2] memory cs = _currencies();
        for (uint256 c = 0; c < 2; ++c) {
            for (uint256 i = 0; i < 3; ++i) {
                uint256 cid = handler.ids(i);
                vault.forward(cid, cs[c], true);
                handler.payout(i, c, i != 0 && vault.isSweepable(cid));
                assertEq(vault.balanceOf(cid, cs[c]), 0, "stuck funds");
            }
            assertEq(_held(cs[c], address(vault)), 0, "stuck funds");
        }
        assertEq(handler.violation(), "");
    }
}
