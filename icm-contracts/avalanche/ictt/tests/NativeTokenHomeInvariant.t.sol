// SPDX-License-Identifier: LicenseRef-Ecosystem
pragma solidity 0.8.30;

import {Test} from "@forge-std/Test.sol";
import {StdInvariant} from "@forge-std/StdInvariant.sol";
import {NativeTokenHome} from "../TokenHome/NativeTokenHome.sol";
import {NativeTokenRemote} from "../TokenRemote/NativeTokenRemote.sol";
import {ERC20TokenRemote} from "../TokenRemote/ERC20TokenRemote.sol";
import {TokenRemoteSettings} from "../TokenRemote/interfaces/ITokenRemote.sol";
import {SendTokensInput} from "../interfaces/ITokenTransferrer.sol";
import {WrappedNativeToken} from "../WrappedNativeToken.sol";
import {
    ITeleporterMessenger,
    TeleporterMessageInput,
    TeleporterMessage,
    TeleporterFeeInfo,
    TeleporterMessageReceipt
} from "@teleporter/ITeleporterMessenger.sol";
import {ITeleporterReceiver} from "@teleporter/ITeleporterReceiver.sol";
import {IWarpMessenger} from "@subnet-evm/IWarpMessenger.sol";
import {INativeMinter} from "@subnet-evm/INativeMinter.sol";

/// @dev Minimal asynchronous Teleporter Registry + Messenger simulating out-of-order cross-chain delivery.
contract AsyncNativeTeleporterRouter is ITeleporterMessenger {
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
    address public nativeRemote;
    address public erc20Remote;

    uint256 public nonce;
    QueuedMessage[] public queue;

    constructor(bytes32 _homeChainID) {
        homeChainID = _homeChainID;
    }

    function setEndpoints(address _tokenHome, address _nativeRemote, address _erc20Remote) external {
        tokenHome = _tokenHome;
        nativeRemote = _nativeRemote;
        erc20Remote = _erc20Remote;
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
        if (msg.sender == nativeRemote) {
            srcChain = bytes32(uint256(2));
        } else if (msg.sender == erc20Remote) {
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

/// @dev Mock Subnet-EVM Native Minter precompile (0x0200000000000000000000000000000000000001)
contract MockNativeMinter is Test {
    function mintNativeCoin(address addr, uint256 amount) external {
        vm.deal(addr, addr.balance + amount);
    }
}

contract NativeTokenHomeHandler is Test {
    WrappedNativeToken public wavax;
    NativeTokenHome public nativeHome;
    NativeTokenRemote public nativeRemote;
    ERC20TokenRemote public erc20Remote;
    AsyncNativeTeleporterRouter public teleporter;

    bytes32 public constant HOME_CHAIN_ID = bytes32(uint256(1));
    bytes32 public constant NATIVE_REMOTE_CHAIN_ID = bytes32(uint256(2));
    bytes32 public constant ERC20_REMOTE_CHAIN_ID = bytes32(uint256(3));
    address public constant BURNED_TX_FEES_ADDRESS = 0x0100000000000000000000000000000000000000;

    address[] public actors;

    constructor(
        WrappedNativeToken _wavax,
        NativeTokenHome _nativeHome,
        NativeTokenRemote _nativeRemote,
        ERC20TokenRemote _erc20Remote,
        AsyncNativeTeleporterRouter _teleporter
    ) {
        wavax = _wavax;
        nativeHome = _nativeHome;
        nativeRemote = _nativeRemote;
        erc20Remote = _erc20Remote;
        teleporter = _teleporter;

        actors.push(address(0x1111));
        actors.push(address(0x2222));
        actors.push(address(0x3333));

        for (uint256 i = 0; i < actors.length; i++) {
            vm.deal(actors[i], 1_000_000e18);
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    /// @notice Action 1: Send native AVAX from NativeTokenHome to NativeRemote or ERC20Remote
    function sendNativeFromHome(uint256 actorSeed, uint256 amount, uint256 feeAmount, bool toErc20Remote) external {
        address actor = _actor(actorSeed);
        uint256 bal = actor.balance;
        if (bal == 0) return;

        amount = bound(amount, 1, bal / 10 + 1);
        feeAmount = bound(feeAmount, 0, amount / 10);
        if (amount <= feeAmount) return;

        bytes32 destChain = toErc20Remote ? ERC20_REMOTE_CHAIN_ID : NATIVE_REMOTE_CHAIN_ID;
        address destBridge = toErc20Remote ? address(erc20Remote) : address(nativeRemote);

        SendTokensInput memory input = SendTokensInput({
            destinationBlockchainID: destChain,
            destinationTokenTransferrerAddress: destBridge,
            recipient: actor,
            primaryFeeTokenAddress: address(wavax),
            primaryFee: feeAmount,
            secondaryFee: 0,
            requiredGasLimit: 250_000,
            multiHopFallback: address(0)
        });

        vm.prank(actor);
        nativeHome.send{value: amount}(input);
    }

    /// @notice Action 2: Send native tokens from NativeRemote back to NativeTokenHome
    function sendNativeBackToHome(uint256 actorSeed, uint256 amount, uint256 feeAmount) external {
        address actor = _actor(actorSeed);
        uint256 bal = actor.balance;
        if (bal == 0) return;

        amount = bound(amount, 1, bal / 10 + 1);
        feeAmount = bound(feeAmount, 0, amount / 10);
        if (amount <= feeAmount) return;

        SendTokensInput memory input = SendTokensInput({
            destinationBlockchainID: HOME_CHAIN_ID,
            destinationTokenTransferrerAddress: address(nativeHome),
            recipient: actor,
            primaryFeeTokenAddress: address(nativeRemote),
            primaryFee: feeAmount,
            secondaryFee: 0,
            requiredGasLimit: 250_000,
            multiHopFallback: address(0)
        });

        vm.prank(actor);
        nativeRemote.send{value: amount}(input);
    }

    /// @notice Action 3: Multi-hop send from NativeRemote -> NativeTokenHome -> ERC20Remote
    function sendNativeMultiHopToErc20(uint256 actorSeed, uint256 amount, uint256 primaryFee, uint256 secondaryFee) external {
        address actor = _actor(actorSeed);
        uint256 bal = actor.balance;
        if (bal == 0) return;

        amount = bound(amount, 1, bal / 10 + 1);
        primaryFee = bound(primaryFee, 0, amount / 10);
        secondaryFee = bound(secondaryFee, 0, (amount - primaryFee) / 10);
        if (amount <= primaryFee + secondaryFee) return;

        SendTokensInput memory input = SendTokensInput({
            destinationBlockchainID: ERC20_REMOTE_CHAIN_ID,
            destinationTokenTransferrerAddress: address(erc20Remote),
            recipient: actor,
            primaryFeeTokenAddress: address(nativeRemote),
            primaryFee: primaryFee,
            secondaryFee: secondaryFee,
            requiredGasLimit: 300_000,
            multiHopFallback: actor
        });

        vm.prank(actor);
        nativeRemote.send{value: amount}(input);
    }

    /// @notice Action 4: Simulate gas fee burns on the remote Subnet-EVM and call reportBurnedTxFees
    function simulateAndReportBurnedFees(uint256 burnAmountSeed) external {
        uint256 maxBurnable = nativeRemote.totalNativeAssetSupply();
        if (maxBurnable <= 1e12) return;
        uint256 burnAmount = bound(burnAmountSeed, 1e12, maxBurnable / 2);
        vm.deal(BURNED_TX_FEES_ADDRESS, BURNED_TX_FEES_ADDRESS.balance + burnAmount);

        try nativeRemote.reportBurnedTxFees(250_000) {} catch {}
    }

    /// @notice Action 5: Deliver arbitrary queued Teleporter message
    function deliverQueuedMessage(uint256 indexSeed) external {
        uint256 len = teleporter.queueLength();
        if (len == 0) return;

        uint256 index = indexSeed % len;
        (, , , , , bool delivered) = teleporter.queue(index);
        if (delivered) return;

        try teleporter.deliverMessage(index) {} catch {}
    }
}

contract NativeTokenHomeInvariantTest is StdInvariant, Test {
    WrappedNativeToken public wavax;
    NativeTokenHome public nativeHome;
    NativeTokenRemote public nativeRemote;
    ERC20TokenRemote public erc20Remote;
    AsyncNativeTeleporterRouter public teleporter;
    NativeTokenHomeHandler public handler;

    address public constant WARP_PRECOMPILE = 0x0200000000000000000000000000000000000005;
    address public constant NATIVE_MINTER_PRECOMPILE = 0x0200000000000000000000000000000000000001;

    bytes32 public constant HOME_CHAIN_ID = bytes32(uint256(1));
    bytes32 public constant NATIVE_REMOTE_CHAIN_ID = bytes32(uint256(2));
    bytes32 public constant ERC20_REMOTE_CHAIN_ID = bytes32(uint256(3));
    uint256 public constant INITIAL_RESERVE_IMBALANCE = 100e18;

    function setUp() public {
        // Etch MockNativeMinter bytecode at Subnet-EVM precompile address
        MockNativeMinter minterImpl = new MockNativeMinter();
        vm.etch(NATIVE_MINTER_PRECOMPILE, address(minterImpl).code);

        wavax = new WrappedNativeToken("AVAX");
        teleporter = new AsyncNativeTeleporterRouter(HOME_CHAIN_ID);

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(HOME_CHAIN_ID));
        nativeHome = new NativeTokenHome(address(teleporter), address(this), 1, address(wavax));

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(NATIVE_REMOTE_CHAIN_ID));
        nativeRemote = new NativeTokenRemote(
            TokenRemoteSettings({
                teleporterRegistryAddress: address(teleporter),
                teleporterManager: address(this),
                minTeleporterVersion: 1,
                tokenHomeBlockchainID: HOME_CHAIN_ID,
                tokenHomeAddress: address(nativeHome),
                tokenHomeDecimals: 18
            }),
            "NAVAX",
            INITIAL_RESERVE_IMBALANCE,
            10 // 10% burned fee reporting reward
        );

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(ERC20_REMOTE_CHAIN_ID));
        erc20Remote = new ERC20TokenRemote(
            TokenRemoteSettings({
                teleporterRegistryAddress: address(teleporter),
                teleporterManager: address(this),
                minTeleporterVersion: 1,
                tokenHomeBlockchainID: HOME_CHAIN_ID,
                tokenHomeAddress: address(nativeHome),
                tokenHomeDecimals: 18
            }),
            "Bridged AVAX",
            "bAVAX",
            6
        );

        vm.mockCall(WARP_PRECOMPILE, abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector), abi.encode(HOME_CHAIN_ID));
        teleporter.setEndpoints(address(nativeHome), address(nativeRemote), address(erc20Remote));

        // Register both remotes on NativeTokenHome
        nativeRemote.registerWithHome(TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}));
        erc20Remote.registerWithHome(TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}));
        teleporter.deliverMessage(0);
        teleporter.deliverMessage(1);

        handler = new NativeTokenHomeHandler(wavax, nativeHome, nativeRemote, erc20Remote, teleporter);
        targetContract(address(handler));
    }

    /// @notice Invariant 1: Home WAVAX collateral + initialReserveImbalance always covers NativeRemote circulating supply + scaled ERC20Remote supply
    function invariant_NativeCollateralSolvency() public view {
        uint256 homeWrappedBalance = wavax.balanceOf(address(nativeHome));
        uint256 nativeRemoteSupply = nativeRemote.totalNativeAssetSupply();
        uint256 erc20RemoteHomeEquivalent = erc20Remote.totalSupply() * 1e12;

        assertGe(
            homeWrappedBalance + INITIAL_RESERVE_IMBALANCE,
            nativeRemoteSupply + erc20RemoteHomeEquivalent,
            "INSOLVENCY: Remote supplies exceed NativeTokenHome WAVAX collateral + initialReserveImbalance"
        );
    }

    /// @notice Invariant 2: NativeRemote circulating supply never exceeds Home transferredBalance + initialReserveImbalance
    function invariant_NativeRemoteSupplyBounds() public view {
        uint256 supply = nativeRemote.totalNativeAssetSupply();
        uint256 trackedOnHome = nativeHome.getTransferredBalance(NATIVE_REMOTE_CHAIN_ID, address(nativeRemote));

        assertLe(
            supply,
            trackedOnHome + INITIAL_RESERVE_IMBALANCE,
            "ACCOUNTING_ERROR: NativeRemote supply exceeds Home transferredBalance + initialReserveImbalance"
        );
    }

    /// @notice Invariant 3: NativeTokenHome never retains unexpected raw ETH/AVAX (all locked funds must be wrapped into WAVAX)
    function invariant_NoStrandedRawNativeBalance() public view {
        assertEq(address(nativeHome).balance, 0, "STRANDED_NATIVE: Raw native balance stuck in NativeTokenHome");
    }
}
