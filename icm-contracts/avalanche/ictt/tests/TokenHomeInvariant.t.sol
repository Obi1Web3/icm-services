// SPDX-License-Identifier: LicenseRef-Ecosystem
pragma solidity 0.8.30;

import {Test} from "@forge-std/Test.sol";
import {StdInvariant} from "@forge-std/StdInvariant.sol";
import {ERC20TokenHome} from "../TokenHome/ERC20TokenHome.sol";
import {ERC20TokenRemote} from "../TokenRemote/ERC20TokenRemote.sol";
import {TokenRemoteSettings} from "../TokenRemote/interfaces/ITokenRemote.sol";
import {SendTokensInput, SendAndCallInput} from "../interfaces/ITokenTransferrer.sol";
import {IERC20SendAndCallReceiver} from "../interfaces/IERC20SendAndCallReceiver.sol";
import {
    ITeleporterMessenger,
    TeleporterMessageInput,
    TeleporterMessage,
    TeleporterFeeInfo,
    TeleporterMessageReceipt
} from "@teleporter/ITeleporterMessenger.sol";
import {ITeleporterReceiver} from "@teleporter/ITeleporterReceiver.sol";
import {IWarpMessenger} from "@subnet-evm/IWarpMessenger.sol";
import {ERC20} from "@openzeppelin/contracts@5.1.0/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts@5.1.0/token/ERC20/IERC20.sol";

/// @dev Fee-on-transfer ERC20 mock (1% fee burned on every transfer) to stress balance-delta accounting.
contract FeeOnTransferERC20 is ERC20 {
    uint256 public constant FEE_BPS = 100; // 1%

    constructor() ERC20("Fee Token", "FEE") {
        _mint(msg.sender, 1e28);
    }

    function _update(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0) && value > 0) {
            uint256 fee = (value * FEE_BPS) / 10_000;
            if (fee > 0) {
                super._update(from, address(0), fee);
                value -= fee;
            }
        }
        super._update(from, to, value);
    }
}

/// @dev Configurable sendAndCall receiver that either accepts tokens or reverts to test rollback/fallback.
contract MockCallableReceiver is IERC20SendAndCallReceiver {
    bool public shouldRevert;

    function setShouldRevert(bool _shouldRevert) external {
        shouldRevert = _shouldRevert;
    }

    function receiveTokens(bytes32, address, address, address, uint256, bytes calldata) external view {
        if (shouldRevert) {
            revert("MockCallableReceiver: forced revert");
        }
    }
}

/// @dev Minimal asynchronous Teleporter Registry + Messenger simulating out-of-order cross-chain delivery.
contract AsyncTeleporterRouter is ITeleporterMessenger {
    struct QueuedMessage {
        bytes32 sourceBlockchainID;
        address originSenderAddress;
        bytes32 destinationBlockchainID;
        address destinationAddress;
        bytes message;
        bool delivered;
    }

    bytes32 public immutable homeChainID;
    address public tokenHome;
    address public remoteA;
    address public remoteB;

    uint256 public nonce;
    QueuedMessage[] public queue;

    constructor(bytes32 _homeChainID) {
        homeChainID = _homeChainID;
    }

    function setEndpoints(address _tokenHome, address _remoteA, address _remoteB) external {
        tokenHome = _tokenHome;
        remoteA = _remoteA;
        remoteB = _remoteB;
    }

    function latestVersion() external pure returns (uint256) { return 1; }
    function getLatestTeleporter() external view returns (ITeleporterMessenger) { return ITeleporterMessenger(address(this)); }
    function getTeleporterFromVersion(uint256) external view returns (ITeleporterMessenger) { return ITeleporterMessenger(address(this)); }
    function getVersionFromAddress(address) external pure returns (uint256) { return 1; }

    function sendCrossChainMessage(TeleporterMessageInput calldata messageInput)
        external
        returns (bytes32 messageID)
    {
        bytes32 srcChain = homeChainID;
        if (msg.sender == remoteA) {
            srcChain = bytes32(uint256(2));
        } else if (msg.sender == remoteB) {
            srcChain = bytes32(uint256(3));
        }

        messageID = keccak256(abi.encode(srcChain, msg.sender, nonce++));
        queue.push(
            QueuedMessage({
                sourceBlockchainID: srcChain,
                originSenderAddress: msg.sender,
                destinationBlockchainID: messageInput.destinationBlockchainID,
                destinationAddress: messageInput.destinationAddress,
                message: messageInput.message,
                delivered: false
            })
        );
    }

    function queueLength() external view returns (uint256) {
        return queue.length;
    }

    function deliverMessage(uint256 index) external {
        require(index < queue.length, "Invalid index");
        QueuedMessage storage item = queue[index];
        require(!item.delivered, "Already delivered");
        item.delivered = true;

        ITeleporterReceiver(item.destinationAddress).receiveTeleporterMessage(
            item.sourceBlockchainID,
            item.originSenderAddress,
            item.message
        );
    }

    function receiveCrossChainMessage(uint32, address) external {}
    function retryMessageExecution(bytes32, TeleporterMessage calldata) external {}
    function retrySendCrossChainMessage(TeleporterMessage calldata) external {}
    function addFeeAmount(bytes32, address, uint256) external {}
    function sendSpecifiedReceipts(bytes32, bytes32[] calldata, TeleporterFeeInfo calldata, address[] calldata) external pure returns (bytes32) { return bytes32(0); }
    function redeemRelayerRewards(address) external {}
    function getMessageHash(bytes32) external pure returns (bytes32) { return bytes32(0); }
    function messageReceived(bytes32) external pure returns (bool) { return false; }
    function getRelayerRewardAddress(bytes32) external pure returns (address) { return address(0); }
    function checkRelayerRewardAmount(address, address) external pure returns (uint256) { return 0; }
    function getFeeInfo(bytes32) external pure returns (address, uint256) { return (address(0), 0); }
    function getNextMessageID(bytes32) external pure returns (bytes32) { return bytes32(0); }
    function getReceiptQueueSize(bytes32) external pure returns (uint256) { return 0; }
    function getReceiptAtIndex(bytes32, uint256) external pure returns (TeleporterMessageReceipt memory) {
        return TeleporterMessageReceipt(0, address(0));
    }
}

contract TokenHomeHandler is Test {
    FeeOnTransferERC20 public underlying;
    ERC20TokenHome public tokenHome;
    ERC20TokenRemote public remoteA; // 18 decimals (multiplier = 1)
    ERC20TokenRemote public remoteB; // 6 decimals (multiplier = 1e12, divide = true)
    AsyncTeleporterRouter public teleporter;
    MockCallableReceiver public callableReceiver;

    bytes32 public constant HOME_CHAIN_ID = bytes32(uint256(1));
    bytes32 public constant REMOTE_A_CHAIN_ID = bytes32(uint256(2));
    bytes32 public constant REMOTE_B_CHAIN_ID = bytes32(uint256(3));

    address[] public actors;

    constructor(
        FeeOnTransferERC20 _underlying,
        ERC20TokenHome _tokenHome,
        ERC20TokenRemote _remoteA,
        ERC20TokenRemote _remoteB,
        AsyncTeleporterRouter _teleporter,
        MockCallableReceiver _callableReceiver
    ) {
        underlying = _underlying;
        tokenHome = _tokenHome;
        remoteA = _remoteA;
        remoteB = _remoteB;
        teleporter = _teleporter;
        callableReceiver = _callableReceiver;

        actors.push(address(0x1111));
        actors.push(address(0x2222));
        actors.push(address(0x3333));

        for (uint256 i = 0; i < actors.length; i++) {
            deal(address(underlying), actors[i], 1_000_000e18);
            vm.prank(actors[i]);
            underlying.approve(address(tokenHome), type(uint256).max);
        }
    }

    function _getActor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    /// @notice Action 1: Lock FeeOnTransfer underlying on TokenHome and send to Remote A or B
    function sendFromHome(uint256 actorSeed, uint256 amount, uint256 feeAmount, bool toRemoteB) external {
        address actor = _getActor(actorSeed);
        uint256 bal = underlying.balanceOf(actor);
        if (bal == 0) return;

        amount = bound(amount, 1, bal);
        feeAmount = bound(feeAmount, 0, amount / 10);
        if (amount <= feeAmount) return;

        bytes32 destChain = toRemoteB ? REMOTE_B_CHAIN_ID : REMOTE_A_CHAIN_ID;
        address destBridge = toRemoteB ? address(remoteB) : address(remoteA);

        SendTokensInput memory input = SendTokensInput({
            destinationBlockchainID: destChain,
            destinationTokenTransferrerAddress: destBridge,
            recipient: actor,
            primaryFeeTokenAddress: address(underlying),
            primaryFee: feeAmount,
            secondaryFee: 0,
            requiredGasLimit: 250_000,
            multiHopFallback: address(0)
        });

        vm.prank(actor);
        tokenHome.send(input, amount);
    }

    /// @notice Action 2: Top up collateral on TokenHome via addCollateral for Remote A or Remote B
    function addCollateralToHome(uint256 actorSeed, uint256 amount, bool toRemoteB) external {
        address actor = _getActor(actorSeed);
        uint256 bal = underlying.balanceOf(actor);
        if (bal == 0) return;

        amount = bound(amount, 1, bal / 10 + 1);
        bytes32 destChain = toRemoteB ? REMOTE_B_CHAIN_ID : REMOTE_A_CHAIN_ID;
        address destBridge = toRemoteB ? address(remoteB) : address(remoteA);

        vm.prank(actor);
        tokenHome.addCollateral(destChain, destBridge, amount);
    }

    /// @notice Action 3: Execute sendAndCall from Home -> Remote A (with random receiver revert toggle)
    function sendAndCallFromHome(uint256 actorSeed, uint256 amount, uint256 feeAmount, bool forceReceiverRevert) external {
        address actor = _getActor(actorSeed);
        uint256 bal = underlying.balanceOf(actor);
        if (bal == 0) return;

        amount = bound(amount, 1, bal);
        feeAmount = bound(feeAmount, 0, amount / 10);
        if (amount <= feeAmount) return;

        callableReceiver.setShouldRevert(forceReceiverRevert);

        SendAndCallInput memory input = SendAndCallInput({
            destinationBlockchainID: REMOTE_A_CHAIN_ID,
            destinationTokenTransferrerAddress: address(remoteA),
            recipientContract: address(callableReceiver),
            recipientPayload: hex"deadbeef",
            recipientGasLimit: 100_000,
            fallbackRecipient: actor,
            primaryFeeTokenAddress: address(underlying),
            primaryFee: feeAmount,
            secondaryFee: 0,
            requiredGasLimit: 300_000,
            multiHopFallback: actor
        });

        vm.prank(actor);
        tokenHome.sendAndCall(input, amount);
    }

    /// @notice Action 4: Initiate MULTI_HOP_SEND from Remote A -> Home -> Remote B (or vice versa)
    function sendMultiHop(uint256 actorSeed, uint256 amount, uint256 primaryFee, uint256 secondaryFee, bool fromAtoB) external {
        address actor = _getActor(actorSeed);
        ERC20TokenRemote sourceRemote = fromAtoB ? remoteA : remoteB;
        ERC20TokenRemote destRemote = fromAtoB ? remoteB : remoteA;
        bytes32 destChainID = fromAtoB ? REMOTE_B_CHAIN_ID : REMOTE_A_CHAIN_ID;

        uint256 remoteBal = sourceRemote.balanceOf(actor);
        if (remoteBal == 0) return;

        amount = bound(amount, 1, remoteBal);
        primaryFee = bound(primaryFee, 0, amount / 10);
        secondaryFee = bound(secondaryFee, 0, (amount - primaryFee) / 10);
        if (amount <= primaryFee + secondaryFee) return;

        SendTokensInput memory input = SendTokensInput({
            destinationBlockchainID: destChainID,
            destinationTokenTransferrerAddress: address(destRemote),
            recipient: actor,
            primaryFeeTokenAddress: address(sourceRemote),
            primaryFee: primaryFee,
            secondaryFee: secondaryFee,
            requiredGasLimit: 300_000,
            multiHopFallback: actor
        });

        vm.prank(actor);
        sourceRemote.send(input, amount);
    }

    /// @notice Action 5: Send tokens back from Remote to Home
    function sendBackToHome(uint256 actorSeed, uint256 amount, uint256 feeAmount, bool fromRemoteB) external {
        address actor = _getActor(actorSeed);
        ERC20TokenRemote sourceRemote = fromRemoteB ? remoteB : remoteA;

        uint256 remoteBal = sourceRemote.balanceOf(actor);
        if (remoteBal == 0) return;

        amount = bound(amount, 1, remoteBal);
        feeAmount = bound(feeAmount, 0, amount / 10);
        if (amount <= feeAmount) return;

        SendTokensInput memory input = SendTokensInput({
            destinationBlockchainID: HOME_CHAIN_ID,
            destinationTokenTransferrerAddress: address(tokenHome),
            recipient: actor,
            primaryFeeTokenAddress: address(sourceRemote),
            primaryFee: feeAmount,
            secondaryFee: 0,
            requiredGasLimit: 250_000,
            multiHopFallback: address(0)
        });

        vm.prank(actor);
        sourceRemote.send(input, amount);
    }

    /// @notice Action 6: Deliver an arbitrary queued Teleporter message
    function deliverQueuedMessage(uint256 indexSeed) external {
        uint256 len = teleporter.queueLength();
        if (len == 0) return;

        uint256 index = indexSeed % len;
        (, , , , , bool delivered) = teleporter.queue(index);
        if (delivered) return;

        try teleporter.deliverMessage(index) {} catch {}
    }
}

contract TokenHomeInvariantTest is StdInvariant, Test {
    FeeOnTransferERC20 public underlying;
    ERC20TokenHome public tokenHome;
    ERC20TokenRemote public remoteA;
    ERC20TokenRemote public remoteB;
    AsyncTeleporterRouter public teleporter;
    MockCallableReceiver public callableReceiver;
    TokenHomeHandler public handler;

    address public constant WARP_PRECOMPILE = 0x0200000000000000000000000000000000000005;
    bytes32 public constant HOME_CHAIN_ID = bytes32(uint256(1));
    bytes32 public constant REMOTE_A_CHAIN_ID = bytes32(uint256(2));
    bytes32 public constant REMOTE_B_CHAIN_ID = bytes32(uint256(3));

    function setUp() public {
        underlying = new FeeOnTransferERC20();
        teleporter = new AsyncTeleporterRouter(HOME_CHAIN_ID);
        callableReceiver = new MockCallableReceiver();

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(HOME_CHAIN_ID));
        tokenHome = new ERC20TokenHome(address(teleporter), address(this), 1, address(underlying), 18);

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(REMOTE_A_CHAIN_ID));
        remoteA = new ERC20TokenRemote(
            TokenRemoteSettings({
                teleporterRegistryAddress: address(teleporter),
                teleporterManager: address(this),
                minTeleporterVersion: 1,
                tokenHomeBlockchainID: HOME_CHAIN_ID,
                tokenHomeAddress: address(tokenHome),
                tokenHomeDecimals: 18
            }),
            "Remote A Token",
            "RMTA",
            18
        );

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(REMOTE_B_CHAIN_ID));
        remoteB = new ERC20TokenRemote(
            TokenRemoteSettings({
                teleporterRegistryAddress: address(teleporter),
                teleporterManager: address(this),
                minTeleporterVersion: 1,
                tokenHomeBlockchainID: HOME_CHAIN_ID,
                tokenHomeAddress: address(tokenHome),
                tokenHomeDecimals: 18
            }),
            "Remote B Token",
            "RMTB",
            6
        );

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(HOME_CHAIN_ID));
        teleporter.setEndpoints(address(tokenHome), address(remoteA), address(remoteB));

        remoteA.registerWithHome(TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}));
        remoteB.registerWithHome(TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}));
        teleporter.deliverMessage(0);
        teleporter.deliverMessage(1);

        handler = new TokenHomeHandler(underlying, tokenHome, remoteA, remoteB, teleporter, callableReceiver);
        targetContract(address(handler));
    }

    function invariant_CollateralSolvency() public view {
        uint256 homeUnderlyingBalance = underlying.balanceOf(address(tokenHome));
        uint256 remoteASupply = remoteA.totalSupply();
        uint256 remoteBHomeEquivalent = remoteB.totalSupply() * 1e12;

        assertGe(
            homeUnderlyingBalance,
            remoteASupply + remoteBHomeEquivalent,
            "INSOLVENCY: Remote supply exceeds TokenHome underlying collateral"
        );
    }

    function invariant_RemoteBalanceAccountingBounds() public view {
        uint256 trackedBalanceA = tokenHome.getTransferredBalance(REMOTE_A_CHAIN_ID, address(remoteA));
        uint256 trackedBalanceB = tokenHome.getTransferredBalance(REMOTE_B_CHAIN_ID, address(remoteB));
        uint256 homeUnderlyingBalance = underlying.balanceOf(address(tokenHome));

        assertGe(
            homeUnderlyingBalance,
            trackedBalanceA + (trackedBalanceB * 1e12),
            "ACCOUNTING_ERROR: Tracked remote balances exceed physical collateral"
        );
    }

    function invariant_MultiplierConsistency() public view {
        uint256 trackedBalanceB = tokenHome.getTransferredBalance(REMOTE_B_CHAIN_ID, address(remoteB));
        uint256 remoteBSupply = remoteB.totalSupply();
        assertGe(
            trackedBalanceB,
            remoteBSupply,
            "SCALING_ERROR: Remote B minted supply exceeds Home tracked balance"
        );
    }
}
