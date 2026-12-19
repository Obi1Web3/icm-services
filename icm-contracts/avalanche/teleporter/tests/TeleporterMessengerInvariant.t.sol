// SPDX-License-Identifier: LicenseRef-Ecosystem
pragma solidity 0.8.30;

import {Test} from "@forge-std/Test.sol";
import {StdInvariant} from "@forge-std/StdInvariant.sol";
import {TeleporterMessengerTest} from "./TeleporterMessengerTest.t.sol";
import {
    TeleporterMessenger,
    TeleporterMessage,
    TeleporterMessageReceipt,
    TeleporterMessageInput,
    TeleporterFeeInfo,
    IWarpMessenger,
    WarpMessage
} from "../TeleporterMessenger.sol";
import {ITeleporterReceiver} from "../ITeleporterReceiver.sol";
import {UnitTestMockERC20} from "@mocks/UnitTestMockERC20.sol";

/// @dev Configurable receiver for inbound Teleporter messages (can succeed or revert to test retryMessageExecution).
contract MockTeleporterEndpoint is ITeleporterReceiver {
    bool public shouldRevert;
    uint256 public executionCount;

    function setShouldRevert(bool _shouldRevert) external {
        shouldRevert = _shouldRevert;
    }

    function receiveTeleporterMessage(bytes32, address, bytes calldata) external {
        if (shouldRevert) {
            revert("MockTeleporterEndpoint: forced failure");
        }
        executionCount++;
    }
}

contract TeleporterHandler is Test {
    bytes32 public constant DEFAULT_SOURCE_BLOCKCHAIN_ID =
        bytes32(hex"abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd");
    bytes32 public constant DEFAULT_DESTINATION_BLOCKCHAIN_ID =
        bytes32(hex"1234567812345678123456781234567812345678123456781234567812345678");
    address public constant DEFAULT_DESTINATION_ADDRESS =
        0xd54e3E251b9b0EEd3ed70A858e927bbC2659587d;
    address public constant WARP_PRECOMPILE_ADDRESS =
        0x0200000000000000000000000000000000000005;

    TeleporterMessenger public messenger;
    UnitTestMockERC20 public feeToken;
    MockTeleporterEndpoint public receiver;

    address[] public actors;
    address[] public relayers;

    // Outbound message tracking
    bytes32[] public sentMessageIDs;
    mapping(bytes32 => uint256) public outboundNonceByID;
    mapping(bytes32 => uint256) public outboundFeeByID;
    mapping(bytes32 => bool) public receiptProcessedForOutbound;
    uint256 public ghostTotalOutboundFeesEscrowed;
    uint256 public ghostTotalOutboundFeesReleased;
    uint256 public outboundNonceCounter;

    // Inbound message tracking
    uint256 public inboundNonce = 1;
    bytes32[] public deliveredInboundIDs;
    mapping(bytes32 => bytes) public inboundMessages;
    mapping(bytes32 => bool) public inboundExecutedSuccessfully;
    uint256 public ghostExpectedReceiptQueueSize;

    constructor(
        TeleporterMessenger _messenger,
        UnitTestMockERC20 _feeToken,
        MockTeleporterEndpoint _receiver
    ) {
        messenger = _messenger;
        feeToken = _feeToken;
        receiver = _receiver;

        actors.push(address(0x1111));
        actors.push(address(0x2222));
        actors.push(address(0x3333));

        relayers.push(address(0xAAAA));
        relayers.push(address(0xBBBB));

        for (uint256 i = 0; i < actors.length; i++) {
            deal(address(feeToken), actors[i], 1_000_000e18);
            vm.prank(actors[i]);
            feeToken.approve(address(messenger), type(uint256).max);
        }
    }

    function _actor(uint256 seed) internal view returns (address) {
        return actors[seed % actors.length];
    }

    function _relayer(uint256 seed) internal view returns (address) {
        return relayers[seed % relayers.length];
    }

    /// @notice Action 1: Send a new outbound cross-chain message with escrowed ERC20 fee
    function sendOutboundMessage(uint256 actorSeed, uint256 feeAmount, uint256 gasLimitSeed) external {
        address actor = _actor(actorSeed);
        uint256 bal = feeToken.balanceOf(actor);
        if (bal == 0) return;

        feeAmount = bound(feeAmount, 0, bal / 20 + 1);
        uint256 reqGas = bound(gasLimitSeed, 50_000, 500_000);

        address[] memory allowed = new address[](0);
        TeleporterMessageInput memory input = TeleporterMessageInput({
            destinationBlockchainID: DEFAULT_SOURCE_BLOCKCHAIN_ID,
            destinationAddress: DEFAULT_DESTINATION_ADDRESS,
            feeInfo: TeleporterFeeInfo({feeTokenAddress: address(feeToken), amount: feeAmount}),
            requiredGasLimit: reqGas,
            allowedRelayerAddresses: allowed,
            message: abi.encodePacked(actor, inboundNonce)
        });

        vm.mockCall(
            WARP_PRECOMPILE_ADDRESS,
            abi.encodeWithSelector(IWarpMessenger.sendWarpMessage.selector),
            abi.encode(bytes32(0))
        );

        uint256 qBefore = messenger.getReceiptQueueSize(DEFAULT_SOURCE_BLOCKCHAIN_ID);
        vm.prank(actor);
        bytes32 msgID = messenger.sendCrossChainMessage(input);
        uint256 qAfter = messenger.getReceiptQueueSize(DEFAULT_SOURCE_BLOCKCHAIN_ID);

        // Sending an outbound message automatically attaches & pops pending receipts for that chain
        if (qBefore > qAfter) {
            if (qBefore > qAfter) {
            outboundNonceCounter++;
            ghostExpectedReceiptQueueSize -= (qBefore - qAfter);
        }
        }

        ghostTotalOutboundFeesEscrowed += feeAmount;
        sentMessageIDs.push(msgID);
        outboundNonceCounter++;
        outboundNonceByID[msgID] = outboundNonceCounter;
        outboundFeeByID[msgID] = feeAmount;
    }

    /// @notice Action 2: Top up fee on an existing un-receipted outbound message via addFeeAmount
    function addFeeToOutbound(uint256 msgSeed, uint256 actorSeed, uint256 extraFee) external {
        if (sentMessageIDs.length == 0) return;
        bytes32 msgID = sentMessageIDs[msgSeed % sentMessageIDs.length];
        if (receiptProcessedForOutbound[msgID]) return;

        address actor = _actor(actorSeed);
        uint256 bal = feeToken.balanceOf(actor);
        if (bal == 0) return;

        extraFee = bound(extraFee, 1, bal / 20 + 1);

        vm.prank(actor);
        messenger.addFeeAmount(msgID, address(feeToken), extraFee);
        ghostTotalOutboundFeesEscrowed += extraFee;
        outboundFeeByID[msgID] += extraFee;
    }

    /// @notice Action 3: Deliver a fresh inbound Warp message (with optional outbound receipt) or attempt replay
    function deliverInboundMessage(uint256 relayerSeed, bool forceReceiverRevert, bool attemptReplay, bool attachOutboundReceipt) external {
        address relayer = _relayer(relayerSeed);
        uint256 nonceToUse = inboundNonce;

        if (attemptReplay && deliveredInboundIDs.length > 0) {
            bytes32 existingID = deliveredInboundIDs[relayerSeed % deliveredInboundIDs.length];
            TeleporterMessage memory replayMsg = abi.decode(inboundMessages[existingID], (TeleporterMessage));

            WarpMessage memory warpReplay = WarpMessage({
                sourceChainID: DEFAULT_SOURCE_BLOCKCHAIN_ID,
                originSenderAddress: address(messenger),
                payload: abi.encode(replayMsg)
            });

            vm.mockCall(
                WARP_PRECOMPILE_ADDRESS,
                abi.encodeWithSelector(IWarpMessenger.getVerifiedWarpMessage.selector, uint32(0)),
                abi.encode(warpReplay, true)
            );

            vm.prank(relayer);
            try messenger.receiveCrossChainMessage(0, relayer) {
                revert("REPLAY_BUG: Delivered message executed twice");
            } catch {}
            return;
        }

        receiver.setShouldRevert(forceReceiverRevert);

        // Optionally include an un-receipted outbound message receipt to credit relayer rewards
        TeleporterMessageReceipt[] memory receipts = new TeleporterMessageReceipt[](0);
        bytes32 receiptedOutboundID = bytes32(0);
        if (attachOutboundReceipt && sentMessageIDs.length > 0) {
            bytes32 candidateID = sentMessageIDs[relayerSeed % sentMessageIDs.length];
            if (!receiptProcessedForOutbound[candidateID]) {
                receipts = new TeleporterMessageReceipt[](1);
                receipts[0] = TeleporterMessageReceipt({
                    receivedMessageNonce: outboundNonceByID[candidateID],
                    relayerRewardAddress: relayer
                });
                receiptedOutboundID = candidateID;
            }
        }

        address[] memory allowed = new address[](0);
        TeleporterMessage memory incoming = TeleporterMessage({
            messageNonce: nonceToUse,
            originSenderAddress: address(0x9999),
            destinationBlockchainID: DEFAULT_DESTINATION_BLOCKCHAIN_ID,
            destinationAddress: address(receiver),
            requiredGasLimit: 200_000,
            allowedRelayerAddresses: allowed,
            receipts: receipts,
            message: abi.encode(nonceToUse)
        });

        WarpMessage memory warpMsg = WarpMessage({
            sourceChainID: DEFAULT_SOURCE_BLOCKCHAIN_ID,
            originSenderAddress: address(messenger),
            payload: abi.encode(incoming)
        });

        vm.mockCall(
            WARP_PRECOMPILE_ADDRESS,
            abi.encodeWithSelector(IWarpMessenger.getVerifiedWarpMessage.selector, uint32(0)),
            abi.encode(warpMsg, true)
        );

        bytes32 msgID = messenger.calculateMessageID(
            DEFAULT_SOURCE_BLOCKCHAIN_ID,
            DEFAULT_DESTINATION_BLOCKCHAIN_ID,
            nonceToUse
        );

        vm.prank(relayer);
        messenger.receiveCrossChainMessage(0, relayer);

        inboundNonce++;
        deliveredInboundIDs.push(msgID);
        inboundMessages[msgID] = abi.encode(incoming);
        ghostExpectedReceiptQueueSize++;

        if (receiptedOutboundID != bytes32(0)) {
            receiptProcessedForOutbound[receiptedOutboundID] = true;
            ghostTotalOutboundFeesReleased += outboundFeeByID[receiptedOutboundID];
        }

        if (!forceReceiverRevert) {
            inboundExecutedSuccessfully[msgID] = true;
        }
    }

    /// @notice Action 4: Retry a previously failed inbound message execution
    function retryFailedInbound(uint256 msgSeed, bool succeedNow) external {
        if (deliveredInboundIDs.length == 0) return;
        bytes32 msgID = deliveredInboundIDs[msgSeed % deliveredInboundIDs.length];
        TeleporterMessage memory storedMsg = abi.decode(inboundMessages[msgID], (TeleporterMessage));

        receiver.setShouldRevert(!succeedNow);

        try messenger.retryMessageExecution(DEFAULT_SOURCE_BLOCKCHAIN_ID, storedMsg) {
            if (succeedNow) {
                inboundExecutedSuccessfully[msgID] = true;
            }
        } catch {}
    }

    /// @notice Action 5: Flush pending receipts via sendSpecifiedReceipts
    function flushReceipts(uint256 countSeed) external {
        uint256 qSize = messenger.getReceiptQueueSize(DEFAULT_SOURCE_BLOCKCHAIN_ID);
        if (qSize == 0) return;

        uint256 toSend = bound(countSeed, 1, qSize);
        bytes32[] memory ids = new bytes32[](toSend);
        for (uint256 i = 0; i < toSend; i++) {
            TeleporterMessageReceipt memory r = messenger.getReceiptAtIndex(DEFAULT_SOURCE_BLOCKCHAIN_ID, i);
            ids[i] = messenger.calculateMessageID(
                DEFAULT_SOURCE_BLOCKCHAIN_ID,
                DEFAULT_DESTINATION_BLOCKCHAIN_ID,
                r.receivedMessageNonce
            );
        }

        vm.mockCall(
            WARP_PRECOMPILE_ADDRESS,
            abi.encodeWithSelector(IWarpMessenger.sendWarpMessage.selector),
            abi.encode(bytes32(0))
        );

        address[] memory allowed = new address[](0);
        uint256 qBefore = messenger.getReceiptQueueSize(DEFAULT_SOURCE_BLOCKCHAIN_ID);
        messenger.sendSpecifiedReceipts(
            DEFAULT_SOURCE_BLOCKCHAIN_ID,
            ids,
            TeleporterFeeInfo({feeTokenAddress: address(0), amount: 0}),
            allowed
        );
        uint256 qAfter = messenger.getReceiptQueueSize(DEFAULT_SOURCE_BLOCKCHAIN_ID);

        if (qBefore > qAfter) {
            outboundNonceCounter++;
            ghostExpectedReceiptQueueSize -= (qBefore - qAfter);
        }
    }

    /// @notice Action 6: Redeem accrued relayer rewards
    function redeemRewards(uint256 relayerSeed) external {
        address relayer = _relayer(relayerSeed);
        uint256 reward = messenger.checkRelayerRewardAmount(relayer, address(feeToken));
        if (reward == 0) return;

        vm.prank(relayer);
        messenger.redeemRelayerRewards(address(feeToken));
    }

    function getDeliveredCount() external view returns (uint256) {
        return deliveredInboundIDs.length;
    }

    function getDeliveredID(uint256 idx) external view returns (bytes32) {
        return deliveredInboundIDs[idx];
    }

    function getTotalUnredeemedRelayerRewards() external view returns (uint256 total) {
        for (uint256 i = 0; i < relayers.length; i++) {
            total += messenger.checkRelayerRewardAmount(relayers[i], address(feeToken));
        }
    }

    function getActiveEscrowedFees() external view returns (uint256 total) {
        for (uint256 i = 0; i < sentMessageIDs.length; i++) {
            bytes32 id = sentMessageIDs[i];
            if (messenger.getMessageHash(id) != bytes32(0)) {
                total += outboundFeeByID[id];
            }
        }
    }
}

contract TeleporterMessengerInvariantTest is StdInvariant, TeleporterMessengerTest {
    MockTeleporterEndpoint public receiver;
    TeleporterHandler public handler;

    function setUp() public override {
        super.setUp();
        receiver = new MockTeleporterEndpoint();
        handler = new TeleporterHandler(teleporterMessenger, _mockFeeAsset, receiver);
        targetContract(address(handler));
    }

    /// @notice Invariant 1: Every delivered inbound message ID stays permanently marked as received
    function invariant_NoReplayAndMonotonicDelivery() public view {
        uint256 count = handler.getDeliveredCount();
        for (uint256 i = 0; i < count; i++) {
            bytes32 msgID = handler.getDeliveredID(i);
            assertTrue(
                teleporterMessenger.messageReceived(msgID),
                "REPLAY_VULN: Delivered messageID no longer marked as received"
            );
        }
    }

    /// @notice Invariant 2: Physical feeToken balance covers un-released outbound escrow + unredeemed relayer rewards
    function invariant_OutboundFeeEscrowSolvency() public view {
        uint256 physicalBalance = _mockFeeAsset.balanceOf(address(teleporterMessenger));
        uint256 netEscrowed = handler.getActiveEscrowedFees();
        uint256 unredeemedRewards = handler.getTotalUnredeemedRelayerRewards();

        assertGe(
            physicalBalance,
            netEscrowed + unredeemedRewards,
            "SOLVENCY_ERROR: TeleporterMessenger fee balance below escrowed fees + unredeemed rewards"
        );
    }

    /// @notice Invariant 3: Receipt queue size matches ghost state and all queued entries are valid
    function invariant_ReceiptQueueConsistency() public view {
        uint256 actualSize = teleporterMessenger.getReceiptQueueSize(DEFAULT_SOURCE_BLOCKCHAIN_ID);
        assertEq(
            actualSize,
            handler.ghostExpectedReceiptQueueSize(),
            "QUEUE_ERROR: Receipt queue size diverged from ghost tracking"
        );

        for (uint256 i = 0; i < actualSize; i++) {
            TeleporterMessageReceipt memory r = teleporterMessenger.getReceiptAtIndex(DEFAULT_SOURCE_BLOCKCHAIN_ID, i);
            assertGt(r.receivedMessageNonce, 0, "QUEUE_ERROR: Zero nonce stored in receipt queue");
            assertNotEq(r.relayerRewardAddress, address(0), "QUEUE_ERROR: Zero reward address in receipt queue");
        }
    }
}
