// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

import {DoninkXEscrowReceiver} from "./DoninkXEscrowReceiver.sol";
import {DoninkTransfer} from "./libraries/DoninkTransfer.sol";

/// @notice What the vault checks on the plugin it binds.
interface IDoninkPluginRef {
    function vault() external view returns (address);
}

/// @title DoninkCharityVault
/// @notice DONINK's charity vault: a Verified Charity Registry, the one-shot binding of the DONINK plugin, and
///         segregated per-campaign accounting for two kinds of campaign.
///         - A direct campaign pays a verified charity's wallet, fixed when the campaign opens.
///         - An X campaign is a claim escrow for an X profile, keyed by keccak256(abi.encodePacked(xUserId)). Its
///           funds go to the Ink claim wallet the registry admin records for that profile, after a 48 hour
///           timelock, or, when nobody claimed before the campaign's sunset, to the fallback 501(c)(3)/DAF wallet
///           named when the campaign opened.
/// @dev Non-custodial by construction: the only functions that move funds out are `disburse`, `withdraw` and
///      `sweepToFallback`. All three are permissionless, pay a campaign's whole balance, and can only pay the
///      address fixed for that campaign (the charity wallet, the bound claim wallet, the fallback wallet). The
///      registry admin has no function that withdraws, redirects or seizes a credited balance. The intake pause
///      stops new campaigns and voluntary donations only; forwarding, withdrawing, disbursing and sweeping are
///      never paused.
contract DoninkCharityVault {
    // ───────────── constants ─────────────

    uint8 public constant KIND_DIRECT = 1;
    uint8 public constant KIND_X = 2;

    /// @notice Native ETH is the zero currency, as in Uniswap v4.
    address public constant NATIVE = address(0);

    /// @notice Delay between the admin recording a claim wallet and the first withdrawal to it.
    uint64 public constant CLAIM_TIMELOCK = 48 hours;
    uint32 public constant MIN_SUNSET_DAYS = 90;
    uint32 public constant MAX_SUNSET_DAYS = 180;
    uint32 public constant DEFAULT_SUNSET_DAYS = 90;

    uint8 public constant SOURCE_DONATION = 1;
    uint8 public constant SOURCE_RECEIVER = 2;
    uint8 public constant SOURCE_SURPLUS = 3;

    uint8 public constant PAYOUT_DIRECT = 1;
    uint8 public constant PAYOUT_CLAIM = 2;
    uint8 public constant PAYOUT_FALLBACK = 3;

    // ───────────── storage ─────────────

    /// @notice The Uniswap v4 PoolManager whose ERC-6909 claims the campaign receivers redeem.
    address public immutable poolManager;

    /// @notice Curates the registry and records claim wallets. Cannot move funds.
    address public registryAdmin;
    address public pendingRegistryAdmin;
    /// @notice The DONINK plugin, bound once.
    address public plugin;
    /// @notice When true, no campaign can be opened and no voluntary donation is accepted. Nothing else is paused.
    bool public intakePaused;

    /// @dev 1 idle, 2 inside a guarded function.
    uint256 private _guard = 1;

    struct Charity {
        address wallet; // fixed at registration
        bool registered;
        bool revoked; // final
        bool fallbackEligible; // may be named as an X campaign's fallback (a 501(c)(3)/DAF such as Endaoment)
        uint64 registeredAt;
        bytes32 metadataHash; // hash of the verification record (legal name, EIN, evidence)
    }

    struct Campaign {
        uint8 kind; // 0 unknown, KIND_DIRECT, KIND_X
        uint64 openedAt;
        uint64 sunsetAt; // X only
        address receiver; // CREATE2 DoninkXEscrowReceiver
        bytes32 subject; // charity id (direct) or X profile key (X)
        address payee; // direct only: the charity wallet, fixed at opening
        address fallbackWallet; // X only: fixed at opening
        bytes32 fallbackCharityId; // X only: fixed at opening
    }

    struct Claim {
        address wallet;
        uint64 boundAt;
        uint64 unlockAt;
    }

    struct PayoutRecord {
        address currency;
        uint64 timestamp;
        uint8 reason; // PAYOUT_DIRECT, PAYOUT_CLAIM or PAYOUT_FALLBACK
        address to;
        uint256 amount;
    }

    mapping(bytes32 charityId => Charity) private _charities;
    mapping(uint256 campaignId => Campaign) private _campaigns;
    mapping(bytes32 xKey => Claim) private _claims;
    mapping(uint256 campaignId => PayoutRecord[]) private _payouts;
    /// @notice The campaign a receiver belongs to (zero for any other address).
    mapping(address receiver => uint256 campaignId) public campaignOfReceiver;

    /// @notice Number of campaigns; ids run from 1.
    uint256 public campaignCount;
    /// @notice What the vault owes a campaign in a currency right now.
    mapping(uint256 campaignId => mapping(address currency => uint256)) public balanceOf;
    /// @notice Everything ever credited to a campaign in a currency.
    mapping(uint256 campaignId => mapping(address currency => uint256)) public totalCredited;
    /// @notice Everything ever paid out of a campaign in a currency.
    mapping(uint256 campaignId => mapping(address currency => uint256)) public totalPaidOut;
    /// @notice The sum of every campaign's balance in a currency.
    mapping(address currency => uint256) public totalLiabilities;

    // ───────────── events ─────────────

    event RegistryAdminTransferStarted(address indexed currentAdmin, address indexed pendingAdmin);
    event RegistryAdminTransferred(address indexed previousAdmin, address indexed newAdmin);
    event CharityRegistered(
        bytes32 indexed charityId, address indexed wallet, bool fallbackEligible, bytes32 metadataHash
    );
    event CharityRevoked(bytes32 indexed charityId);
    event FallbackEligibilitySet(bytes32 indexed charityId, bool eligible);
    event PluginBound(address indexed plugin);
    event IntakePauseSet(bool paused);
    event DirectCampaignOpened(
        uint256 indexed campaignId, bytes32 indexed charityId, address indexed payee, address receiver
    );
    event XCampaignOpened(
        uint256 indexed campaignId,
        bytes32 indexed xKey,
        uint256 xUserId,
        address receiver,
        bytes32 fallbackCharityId,
        address fallbackWallet,
        uint64 sunsetAt
    );
    event ClaimWalletBound(bytes32 indexed xKey, address indexed wallet, uint64 unlockAt);
    event ClaimBindCancelled(bytes32 indexed xKey, address indexed wallet);
    event Credited(
        uint256 indexed campaignId, address indexed currency, address indexed from, uint256 amount, uint8 source
    );
    event ReceiverForwarded(
        uint256 indexed campaignId, address indexed currency, uint256 credited, uint256 claimsRedeemed, address caller
    );
    event PaidOut(
        uint256 indexed campaignId,
        address indexed currency,
        address indexed to,
        uint256 amount,
        uint8 reason,
        uint256 recordIndex,
        address caller
    );

    // ───────────── errors ─────────────

    error ZeroAddress();
    error NotRegistryAdmin();
    error NotPendingRegistryAdmin();
    error Reentrancy();
    error IntakePaused();
    error ZeroCharityId();
    error InvalidWallet();
    error CharityAlreadyRegistered();
    error CharityNotVerified();
    error FallbackNotEligible();
    error PluginAlreadyBound();
    error PluginHasNoCode();
    error PluginVaultMismatch();
    error UnknownCampaign();
    error WrongCampaignKind();
    error ZeroXUserId();
    error SunsetOutOfRange();
    error ClaimAlreadyBound();
    error NoClaimBound();
    error ClaimIsFinal();
    error ClaimTimelocked(uint64 unlockAt);
    error SunsetNotReached(uint64 sunsetAt);
    error ClaimedBeforeSunset();
    error NothingToPay();
    error NothingReceived();
    error UseDonateNative();
    error UnexpectedNative();

    // ───────────── modifiers ─────────────

    modifier onlyRegistryAdmin() {
        if (msg.sender != registryAdmin) revert NotRegistryAdmin();
        _;
    }

    modifier nonReentrant() {
        if (_guard != 1) revert Reentrancy();
        _guard = 2;
        _;
        _guard = 1;
    }

    modifier whenIntakeOpen() {
        if (intakePaused) revert IntakePaused();
        _;
    }

    /// @param registryAdmin_ The first registry admin (the deployer in the deploy script, which then starts the
    ///        handover to the Ledger).
    /// @param poolManager_ The chain's Uniswap v4 PoolManager.
    constructor(address registryAdmin_, address poolManager_) {
        if (registryAdmin_ == address(0) || poolManager_ == address(0)) revert ZeroAddress();
        registryAdmin = registryAdmin_;
        poolManager = poolManager_;
        emit RegistryAdminTransferred(address(0), registryAdmin_);
    }

    /// @notice Plain ETH is accepted only from a campaign receiver while `forward` is flushing it, so every wei is
    ///         attributed to a campaign. Donors use `donateNative`.
    /// @dev A receiver sends ETH only from `flush`, which only this vault calls, and only from `forward`.
    receive() external payable {
        if (_guard != 2 || campaignOfReceiver[msg.sender] == 0) revert UnexpectedNative();
    }

    // ───────────── registry admin: two-step handover ─────────────

    /// @notice Starts the handover; `newAdmin` must call `acceptRegistryAdmin`. Zero cancels a pending handover.
    function transferRegistryAdmin(address newAdmin) external onlyRegistryAdmin {
        pendingRegistryAdmin = newAdmin;
        emit RegistryAdminTransferStarted(msg.sender, newAdmin);
    }

    function acceptRegistryAdmin() external {
        if (msg.sender != pendingRegistryAdmin) revert NotPendingRegistryAdmin();
        emit RegistryAdminTransferred(registryAdmin, msg.sender);
        registryAdmin = msg.sender;
        pendingRegistryAdmin = address(0);
    }

    // ───────────── Verified Charity Registry ─────────────

    /// @notice Registers a verified charity. Its wallet is fixed for good: a new wallet is a new charity id.
    /// @param charityId The registry key, for example keccak256("EIN:23-2090486").
    /// @param wallet The charity's Ink wallet.
    /// @param fallbackEligible Whether it may be named as an X campaign's fallback.
    /// @param metadataHash Hash of the verification record.
    function registerCharity(bytes32 charityId, address wallet, bool fallbackEligible, bytes32 metadataHash)
        external
        onlyRegistryAdmin
    {
        if (charityId == bytes32(0)) revert ZeroCharityId();
        if (wallet == address(0) || wallet == address(this)) revert InvalidWallet();
        Charity storage c = _charities[charityId];
        if (c.registered) revert CharityAlreadyRegistered();
        c.wallet = wallet;
        c.registered = true;
        c.fallbackEligible = fallbackEligible;
        c.registeredAt = uint64(block.timestamp);
        c.metadataHash = metadataHash;
        emit CharityRegistered(charityId, wallet, fallbackEligible, metadataHash);
    }

    /// @notice Revokes a charity, for good. It stops new campaigns, new pool launches and new donations for it.
    ///         Balances already credited stay owed to the addresses fixed when their campaigns opened.
    function revokeCharity(bytes32 charityId) external onlyRegistryAdmin {
        Charity storage c = _charities[charityId];
        if (!c.registered || c.revoked) revert CharityNotVerified();
        c.revoked = true;
        c.fallbackEligible = false;
        emit CharityRevoked(charityId);
        emit FallbackEligibilitySet(charityId, false);
    }

    /// @notice Sets whether a verified charity may be named as a fallback by campaigns opened from now on.
    function setFallbackEligible(bytes32 charityId, bool eligible) external onlyRegistryAdmin {
        Charity storage c = _charities[charityId];
        if (!c.registered || c.revoked) revert CharityNotVerified();
        c.fallbackEligible = eligible;
        emit FallbackEligibilitySet(charityId, eligible);
    }

    // ───────────── plugin binding and pause ─────────────

    /// @notice Binds the DONINK plugin, once. The plugin must already point at this vault.
    function bindPlugin(address plugin_) external onlyRegistryAdmin {
        if (plugin != address(0)) revert PluginAlreadyBound();
        if (plugin_ == address(0)) revert ZeroAddress();
        if (plugin_.code.length == 0) revert PluginHasNoCode();
        if (IDoninkPluginRef(plugin_).vault() != address(this)) revert PluginVaultMismatch();
        plugin = plugin_;
        emit PluginBound(plugin_);
    }

    /// @notice Pauses or resumes intake: opening campaigns and `donate` / `donateNative`. It never blocks
    ///         `forward`, `disburse`, `withdraw` or `sweepToFallback`.
    function setIntakePaused(bool paused) external onlyRegistryAdmin {
        intakePaused = paused;
        emit IntakePauseSet(paused);
    }

    // ───────────── campaigns ─────────────

    /// @notice Opens a direct campaign for a verified charity. Anyone may; the payee is the registry's wallet.
    function openDirectCampaign(bytes32 charityId)
        external
        nonReentrant
        whenIntakeOpen
        returns (uint256 campaignId, address receiver)
    {
        Charity storage c = _charities[charityId];
        if (!c.registered || c.revoked) revert CharityNotVerified();
        (campaignId, receiver) = _open(KIND_DIRECT, charityId);
        _campaigns[campaignId].payee = c.wallet;
        emit DirectCampaignOpened(campaignId, charityId, c.wallet, receiver);
    }

    /// @notice Opens an X campaign: a claim escrow for the X profile `xUserId` with its own receiver. Anyone may.
    ///         The fallback wallet and the sunset are fixed here and can never change.
    /// @param xUserId The numeric X user id (not the handle).
    /// @param fallbackCharityId A verified, fallback-eligible charity (a 501(c)(3)/DAF such as Endaoment).
    /// @param sunsetDays 90 to 180; zero means the default, 90.
    function openXCampaign(uint256 xUserId, bytes32 fallbackCharityId, uint32 sunsetDays)
        external
        nonReentrant
        whenIntakeOpen
        returns (uint256 campaignId, address receiver)
    {
        if (xUserId == 0) revert ZeroXUserId();
        Charity storage f = _charities[fallbackCharityId];
        if (!f.registered || f.revoked) revert CharityNotVerified();
        if (!f.fallbackEligible) revert FallbackNotEligible();
        uint32 daysToSunset = sunsetDays == 0 ? DEFAULT_SUNSET_DAYS : sunsetDays;
        if (daysToSunset < MIN_SUNSET_DAYS || daysToSunset > MAX_SUNSET_DAYS) revert SunsetOutOfRange();

        (campaignId, receiver) = _open(KIND_X, xKeyOf(xUserId));
        Campaign storage c = _campaigns[campaignId];
        c.sunsetAt = uint64(block.timestamp) + uint64(daysToSunset) * 1 days;
        c.fallbackWallet = f.wallet;
        c.fallbackCharityId = fallbackCharityId;
        emit XCampaignOpened(campaignId, c.subject, xUserId, receiver, fallbackCharityId, f.wallet, c.sunsetAt);
    }

    function _open(uint8 kind, bytes32 subject) private returns (uint256 campaignId, address receiver) {
        campaignId = campaignCount + 1;
        campaignCount = campaignId;
        receiver = address(new DoninkXEscrowReceiver{salt: bytes32(campaignId)}(poolManager, campaignId));
        Campaign storage c = _campaigns[campaignId];
        c.kind = kind;
        c.openedAt = uint64(block.timestamp);
        c.receiver = receiver;
        c.subject = subject;
        campaignOfReceiver[receiver] = campaignId;
    }

    // ───────────── money in ─────────────

    /// @notice Donates an ERC-20 to a campaign. The campaign is credited with what actually arrived.
    function donate(uint256 campaignId, address token, uint256 amount)
        external
        nonReentrant
        whenIntakeOpen
        returns (uint256 received)
    {
        if (token == NATIVE) revert UseDonateNative();
        _requireAcceptsDonations(campaignId);
        uint256 before = DoninkTransfer.balanceOf(token, address(this));
        DoninkTransfer.safeTransferFrom(token, msg.sender, address(this), amount);
        received = DoninkTransfer.balanceOf(token, address(this)) - before;
        if (received < 1) revert NothingReceived();
        _credit(campaignId, token, msg.sender, received, SOURCE_DONATION);
    }

    /// @notice Donates native ETH to a campaign.
    function donateNative(uint256 campaignId) external payable nonReentrant whenIntakeOpen {
        if (msg.value == 0) revert NothingReceived();
        _requireAcceptsDonations(campaignId);
        _credit(campaignId, NATIVE, msg.sender, msg.value, SOURCE_DONATION);
    }

    /// @notice Anyone: moves what a campaign's receiver holds into the vault and credits the campaign with exactly
    ///         what arrived (balance difference, so a fee-on-transfer token is credited net).
    /// @param currency The currency (zero for native ETH).
    /// @param redeemClaims Redeem the receiver's PoolManager ERC-6909 claims of `currency` first. Pass false to
    ///        move only the ETH or tokens already on the receiver, which never touches the PoolManager.
    /// @return credited What the campaign was credited with.
    function forward(uint256 campaignId, address currency, bool redeemClaims)
        external
        nonReentrant
        returns (uint256 credited)
    {
        address receiver = _campaign(campaignId).receiver;
        uint256 before = _held(currency);
        uint256 redeemed = DoninkXEscrowReceiver(payable(receiver)).flush(currency, redeemClaims);
        credited = _held(currency) - before;
        if (credited != 0) _credit(campaignId, currency, receiver, credited, SOURCE_RECEIVER);
        emit ReceiverForwarded(campaignId, currency, credited, redeemed, msg.sender);
    }

    /// @notice Registry admin: credits a campaign with the vault's unattributed surplus of a currency (tokens sent
    ///         to the vault by mistake, forced ETH). It can only add to a campaign; no credited balance changes.
    function creditSurplus(uint256 campaignId, address currency)
        external
        onlyRegistryAdmin
        nonReentrant
        returns (uint256 surplus)
    {
        _campaign(campaignId);
        surplus = _held(currency) - totalLiabilities[currency];
        if (surplus < 1) revert NothingReceived();
        _credit(campaignId, currency, address(this), surplus, SOURCE_SURPLUS);
    }

    // ───────────── X claim: bind, timelock, cancel ─────────────

    /// @notice Registry admin: records the Ink claim wallet of the verified charity behind an X profile.
    ///         Withdrawals to it open after CLAIM_TIMELOCK. One bind per profile; a pending one can be cancelled.
    function bindClaimWallet(uint256 xUserId, address wallet) external onlyRegistryAdmin {
        if (xUserId == 0) revert ZeroXUserId();
        if (wallet == address(0) || wallet == address(this)) revert InvalidWallet();
        bytes32 xKey = xKeyOf(xUserId);
        Claim storage cl = _claims[xKey];
        if (cl.wallet != address(0)) revert ClaimAlreadyBound();
        uint64 unlockAt = uint64(block.timestamp) + CLAIM_TIMELOCK;
        cl.wallet = wallet;
        cl.boundAt = uint64(block.timestamp);
        cl.unlockAt = unlockAt;
        emit ClaimWalletBound(xKey, wallet, unlockAt);
    }

    /// @notice Registry admin: cancels a bind that is still inside its timelock (hijack protection). Once the
    ///         timelock has passed the bind is final and nobody can change the wallet.
    function cancelPendingBind(uint256 xUserId) external onlyRegistryAdmin {
        bytes32 xKey = xKeyOf(xUserId);
        Claim storage cl = _claims[xKey];
        address wallet = cl.wallet;
        if (wallet == address(0)) revert NoClaimBound();
        if (block.timestamp >= cl.unlockAt) revert ClaimIsFinal();
        delete _claims[xKey];
        emit ClaimBindCancelled(xKey, wallet);
    }

    // ───────────── money out (permissionless, fixed destinations) ─────────────

    /// @notice Anyone: pays a direct campaign's whole balance of `currency` to its charity wallet and records it.
    function disburse(uint256 campaignId, address currency) external nonReentrant returns (uint256 amount) {
        Campaign storage c = _campaign(campaignId);
        if (c.kind != KIND_DIRECT) revert WrongCampaignKind();
        amount = _payout(campaignId, currency, c.payee, PAYOUT_DIRECT);
    }

    /// @notice Anyone: pays an X campaign's whole balance of `currency` to the profile's bound claim wallet, once
    ///         the 48 hour timelock has passed. Never paused.
    function withdraw(uint256 campaignId, address currency) external nonReentrant returns (uint256 amount) {
        Campaign storage c = _campaign(campaignId);
        if (c.kind != KIND_X) revert WrongCampaignKind();
        Claim storage cl = _claims[c.subject];
        address wallet = cl.wallet;
        if (wallet == address(0)) revert NoClaimBound();
        if (block.timestamp < cl.unlockAt) revert ClaimTimelocked(cl.unlockAt);
        amount = _payout(campaignId, currency, wallet, PAYOUT_CLAIM);
    }

    /// @notice Anyone, from the campaign's sunset on: pays an unclaimed X campaign's whole balance of `currency`
    ///         to the fallback wallet named when it opened. A claim wallet bound before the sunset (pending or
    ///         final) keeps the campaign out of reach of the sweep; one bound at or after the sunset does not.
    function sweepToFallback(uint256 campaignId, address currency) external nonReentrant returns (uint256 amount) {
        Campaign storage c = _campaign(campaignId);
        if (c.kind != KIND_X) revert WrongCampaignKind();
        if (block.timestamp < c.sunsetAt) revert SunsetNotReached(c.sunsetAt);
        Claim storage cl = _claims[c.subject];
        if (cl.wallet != address(0) && cl.boundAt < c.sunsetAt) revert ClaimedBeforeSunset();
        amount = _payout(campaignId, currency, c.fallbackWallet, PAYOUT_FALLBACK);
    }

    // ───────────── views ─────────────

    /// @notice The escrow key of an X profile: keccak256(abi.encodePacked(xUserId)) with the id as a uint256.
    function xKeyOf(uint256 xUserId) public pure returns (bytes32) {
        return keccak256(abi.encodePacked(xUserId));
    }

    function charity(bytes32 charityId) external view returns (Charity memory) {
        return _charities[charityId];
    }

    /// @notice Registered and not revoked.
    function isVerifiedCharity(bytes32 charityId) public view returns (bool) {
        Charity storage c = _charities[charityId];
        return c.registered && !c.revoked;
    }

    function campaign(uint256 campaignId) external view returns (Campaign memory) {
        return _campaigns[campaignId];
    }

    /// @notice The claim recorded for an X profile key (all zero when none).
    function claimOf(bytes32 xKey) external view returns (Claim memory) {
        return _claims[xKey];
    }

    /// @notice The fee route of a campaign, read by the plugin at launch.
    function campaignRoute(uint256 campaignId)
        external
        view
        returns (uint8 kind, bytes32 subject, address target, bool active)
    {
        Campaign storage c = _campaigns[campaignId];
        kind = c.kind;
        subject = c.subject;
        if (kind == KIND_DIRECT) {
            target = c.payee;
            active = isVerifiedCharity(subject);
        } else if (kind == KIND_X) {
            target = c.receiver;
            active = true;
        }
    }

    /// @notice The address the receiver of campaign `campaignId` has or will have.
    function predictReceiver(uint256 campaignId) external view returns (address) {
        bytes32 initCodeHash =
            keccak256(bytes.concat(type(DoninkXEscrowReceiver).creationCode, abi.encode(poolManager, campaignId)));
        return address(
            uint160(
                uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), bytes32(campaignId), initCodeHash)))
            )
        );
    }

    /// @notice Whether `sweepToFallback` is open for an X campaign right now.
    function isSweepable(uint256 campaignId) external view returns (bool) {
        Campaign storage c = _campaigns[campaignId];
        if (c.kind != KIND_X || block.timestamp < c.sunsetAt) return false;
        Claim storage cl = _claims[c.subject];
        return cl.wallet == address(0) || cl.boundAt >= c.sunsetAt;
    }

    /// @notice Whether `withdraw` is open for an X campaign right now.
    function isWithdrawable(uint256 campaignId) external view returns (bool) {
        Campaign storage c = _campaigns[campaignId];
        if (c.kind != KIND_X) return false;
        Claim storage cl = _claims[c.subject];
        return cl.wallet != address(0) && block.timestamp >= cl.unlockAt;
    }

    function payoutCount(uint256 campaignId) external view returns (uint256) {
        return _payouts[campaignId].length;
    }

    function payoutAt(uint256 campaignId, uint256 index) external view returns (PayoutRecord memory) {
        return _payouts[campaignId][index];
    }

    /// @notice What the vault holds of a currency beyond what it owes its campaigns.
    function unattributedSurplus(address currency) external view returns (uint256) {
        return _held(currency) - totalLiabilities[currency];
    }

    // ───────────── internals ─────────────

    function _campaign(uint256 campaignId) private view returns (Campaign storage c) {
        c = _campaigns[campaignId];
        if (c.kind == 0) revert UnknownCampaign();
    }

    /// @dev A donor is never credited to a direct campaign whose charity was revoked.
    function _requireAcceptsDonations(uint256 campaignId) private view {
        Campaign storage c = _campaign(campaignId);
        if (c.kind == KIND_DIRECT && !isVerifiedCharity(c.subject)) revert CharityNotVerified();
    }

    function _held(address currency) private view returns (uint256) {
        return currency == NATIVE ? address(this).balance : DoninkTransfer.balanceOf(currency, address(this));
    }

    function _credit(uint256 campaignId, address currency, address from, uint256 amount, uint8 source) private {
        balanceOf[campaignId][currency] += amount;
        totalCredited[campaignId][currency] += amount;
        totalLiabilities[currency] += amount;
        emit Credited(campaignId, currency, from, amount, source);
    }

    /// @dev Effects first, then the one interaction. A recipient that refuses the payment reverts the whole call,
    ///      so the balance stays credited.
    function _payout(uint256 campaignId, address currency, address to, uint8 reason) private returns (uint256 amount) {
        amount = balanceOf[campaignId][currency];
        if (amount == 0) revert NothingToPay();
        balanceOf[campaignId][currency] = 0;
        totalPaidOut[campaignId][currency] += amount;
        totalLiabilities[currency] -= amount;
        _payouts[campaignId].push(
            PayoutRecord({
                currency: currency, timestamp: uint64(block.timestamp), reason: reason, to: to, amount: amount
            })
        );
        emit PaidOut(campaignId, currency, to, amount, reason, _payouts[campaignId].length - 1, msg.sender);
        if (currency == NATIVE) DoninkTransfer.sendNative(to, amount);
        else DoninkTransfer.safeTransfer(currency, to, amount);
    }
}
