// SPDX-License-Identifier: LicenseRef-Ecosystem
pragma solidity 0.8.30;

import {Test} from "@forge-std/Test.sol";
import {StdInvariant} from "@forge-std/StdInvariant.sol";
import {ERC20TokenStakingManager} from "../ERC20TokenStakingManager.sol";
import {
    Delegator,
    DelegatorStatus,
    PoSValidatorInfo,
    StakingManagerSettings
} from "../interfaces/IStakingManager.sol";
import {Validator, ValidatorStatus, PChainOwner, InitialValidator} from "../interfaces/IACP99Manager.sol";
import {ValidatorManager, ValidatorManagerSettings} from "../ValidatorManager.sol";
import {ValidatorMessages, ConversionData} from "../ValidatorMessages.sol";
import {ExampleRewardCalculator} from "../ExampleRewardCalculator.sol";
import {ExampleERC20} from "../../mocks/ExampleERC20.sol";
import {ICMInitializable} from "../../utilities/ICMInitializable.sol";
import {IWarpMessenger, WarpMessage} from "@subnet-evm/IWarpMessenger.sol";

contract StakingManagerHandler is Test {
    ERC20TokenStakingManager public stakingManager;
    ValidatorManager public validatorManager;
    ExampleERC20 public token;

    address public constant WARP_PRECOMPILE = 0x0200000000000000000000000000000000000005;
    bytes32 public constant P_CHAIN_ID = bytes32(0);

    bytes32[] public validationIDs;
    bytes32[] public delegationIDs;

    mapping(bytes32 => uint256) public ghostValidatorStake;
    mapping(bytes32 => uint256) public ghostDelegatorStake;
    mapping(bytes32 => uint64) public ghostValidatorDelegatedWeight;
    uint256 public ghostTotalLocked;

    constructor(
        ERC20TokenStakingManager _stakingManager,
        ValidatorManager _validatorManager,
        ExampleERC20 _token
    ) {
        stakingManager = _stakingManager;
        validatorManager = _validatorManager;
        token = _token;
    }

    function initiateValidatorReg(uint256 stakeSeed, uint16 feeBips, uint64 duration) external {
        vm.warp(block.timestamp + 2 hours);
        StakingManagerSettings memory settings = stakingManager.getStakingManagerSettings();
        uint256 stakeAmount = bound(stakeSeed, settings.minimumStakeAmount, settings.maximumStakeAmount);
        stakeAmount = (stakeAmount / settings.weightToValueFactor) * settings.weightToValueFactor;
        if (stakeAmount < settings.minimumStakeAmount) stakeAmount += settings.weightToValueFactor;

        uint16 delegationFee = uint16(bound(feeBips, settings.minimumDelegationFeeBips, 10000));
        uint64 minDuration = uint64(bound(duration, settings.minimumStakeDuration, 365 days));

        address vdrOwner = address(uint160(0x1000 + validationIDs.length));
        deal(address(token), vdrOwner, stakeAmount);

        bytes memory nodeID = abi.encodePacked(bytes20(uint160(0x2000 + validationIDs.length)));
        bytes memory blsKey = new bytes(48);
        blsKey[0] = bytes1(uint8((validationIDs.length % 250) + 1));

        PChainOwner memory pOwner = PChainOwner({threshold: 1, addresses: new address[](1)});
        pOwner.addresses[0] = vdrOwner;

        vm.startPrank(vdrOwner);
        token.approve(address(stakingManager), stakeAmount);
        bytes32 validationID = stakingManager.initiateValidatorRegistration(
            nodeID, blsKey, pOwner, pOwner, delegationFee, minDuration, stakeAmount, vdrOwner
        );
        vm.stopPrank();

        validationIDs.push(validationID);
        ghostValidatorStake[validationID] = stakeAmount;
        ghostTotalLocked += stakeAmount;
    }

    function completeValidatorReg(uint256 vdrIndexSeed, bool registered) external {
        if (validationIDs.length == 0) return;
        bytes32 validationID = validationIDs[vdrIndexSeed % validationIDs.length];
        Validator memory vdr = validatorManager.getValidator(validationID);
        if (vdr.status != ValidatorStatus.PendingAdded) return;

        _mockWarp(
            P_CHAIN_ID,
            ValidatorMessages.packL1ValidatorRegistrationMessage(validationID, registered)
        );
        stakingManager.completeValidatorRegistration(0);

        if (!registered) {
            ghostTotalLocked -= ghostValidatorStake[validationID];
            ghostValidatorStake[validationID] = 0;
        }
    }

    function initiateDelegatorReg(uint256 vdrIndexSeed, uint256 amountSeed) external {
        if (validationIDs.length == 0) return;
        bytes32 validationID = validationIDs[vdrIndexSeed % validationIDs.length];
        Validator memory vdr = validatorManager.getValidator(validationID);
        if (vdr.status != ValidatorStatus.Active) return;

        StakingManagerSettings memory settings = stakingManager.getStakingManagerSettings();
        uint64 maxWeight = vdr.startingWeight * settings.maximumStakeMultiplier;
        if (vdr.weight >= maxWeight) return;

        uint64 availWeight = maxWeight - vdr.weight;
        uint64 addWeight = uint64(bound(amountSeed, 1, availWeight));
        uint256 delegationAmount = uint256(addWeight) * settings.weightToValueFactor;

        address delegatorAddr = address(uint160(0x5000 + delegationIDs.length));
        deal(address(token), delegatorAddr, delegationAmount);

        vm.startPrank(delegatorAddr);
        token.approve(address(stakingManager), delegationAmount);
        bytes32 delegationID = stakingManager.initiateDelegatorRegistration(
            validationID, delegationAmount, delegatorAddr
        );
        vm.stopPrank();

        delegationIDs.push(delegationID);
        ghostDelegatorStake[delegationID] = delegationAmount;
        ghostValidatorDelegatedWeight[validationID] += addWeight;
        ghostTotalLocked += delegationAmount;
    }

    function completeDelegatorReg(uint256 delIndexSeed) external {
        if (delegationIDs.length == 0) return;
        bytes32 delegationID = delegationIDs[delIndexSeed % delegationIDs.length];
        Delegator memory del = stakingManager.getDelegatorInfo(delegationID);
        if (del.status != DelegatorStatus.PendingAdded) return;

        Validator memory vdr = validatorManager.getValidator(del.validationID);
        if (vdr.status != ValidatorStatus.Completed) {
            _mockWarp(
                P_CHAIN_ID,
                ValidatorMessages.packL1ValidatorWeightMessage(
                    del.validationID, vdr.sentNonce, vdr.weight
                )
            );
        }
        stakingManager.completeDelegatorRegistration(delegationID, 0);

        if (vdr.status == ValidatorStatus.Completed) {
            ghostValidatorDelegatedWeight[del.validationID] -= del.weight;
            ghostTotalLocked -= ghostDelegatorStake[delegationID];
            ghostDelegatorStake[delegationID] = 0;
        }
    }

    function initiateDelegatorExit(uint256 delIndexSeed, uint64 timeSkip, bool byValidator) external {
        if (delegationIDs.length == 0) return;
        bytes32 delegationID = delegationIDs[delIndexSeed % delegationIDs.length];
        Delegator memory del = stakingManager.getDelegatorInfo(delegationID);
        if (del.status != DelegatorStatus.Active) return;

        Validator memory vdr = validatorManager.getValidator(del.validationID);
        PoSValidatorInfo memory posVdr = stakingManager.getStakingValidator(del.validationID);
        StakingManagerSettings memory settings = stakingManager.getStakingManagerSettings();

        uint256 skip = bound(timeSkip, settings.minimumStakeDuration + 1, 30 days);
        vm.warp(block.timestamp + skip);

        address caller = del.owner;
        if (byValidator) {
            if (block.timestamp < vdr.startTime + posVdr.minStakeDuration) return;
            caller = posVdr.owner;
        }

        vm.prank(caller);
        stakingManager.forceInitiateDelegatorRemoval(delegationID, false, 0);

        ghostValidatorDelegatedWeight[del.validationID] -= del.weight;
        if (vdr.status == ValidatorStatus.Completed) {
            ghostTotalLocked -= ghostDelegatorStake[delegationID];
            ghostDelegatorStake[delegationID] = 0;
        }
    }

    function completeDelegatorExit(uint256 delIndexSeed) external {
        if (delegationIDs.length == 0) return;
        bytes32 delegationID = delegationIDs[delIndexSeed % delegationIDs.length];
        Delegator memory del = stakingManager.getDelegatorInfo(delegationID);
        if (del.status != DelegatorStatus.PendingRemoved) return;

        Validator memory vdr = validatorManager.getValidator(del.validationID);
        if (vdr.status != ValidatorStatus.Completed) {
            _mockWarp(
                P_CHAIN_ID,
                ValidatorMessages.packL1ValidatorWeightMessage(
                    del.validationID, vdr.sentNonce, vdr.weight
                )
            );
        }
        stakingManager.completeDelegatorRemoval(delegationID, 0);

        ghostTotalLocked -= ghostDelegatorStake[delegationID];
        ghostDelegatorStake[delegationID] = 0;
    }

    function initiateValidatorExit(uint256 vdrIndexSeed, uint64 timeSkip) external {
        if (validationIDs.length == 0) return;
        bytes32 validationID = validationIDs[vdrIndexSeed % validationIDs.length];
        Validator memory vdr = validatorManager.getValidator(validationID);
        if (vdr.status != ValidatorStatus.Active) return;

        PoSValidatorInfo memory posVdr = stakingManager.getStakingValidator(validationID);
        uint256 skip = bound(timeSkip, posVdr.minStakeDuration + 1, 30 days);
        vm.warp(block.timestamp + skip);

        vm.prank(posVdr.owner);
        stakingManager.forceInitiateValidatorRemoval(validationID, false, 0);
    }

    function completeValidatorExit(uint256 vdrIndexSeed) external {
        if (validationIDs.length == 0) return;
        bytes32 validationID = validationIDs[vdrIndexSeed % validationIDs.length];
        Validator memory vdr = validatorManager.getValidator(validationID);
        if (vdr.status != ValidatorStatus.PendingRemoved) return;

        _mockWarp(
            P_CHAIN_ID,
            ValidatorMessages.packL1ValidatorRegistrationMessage(validationID, false)
        );
        stakingManager.completeValidatorRemoval(0);

        ghostTotalLocked -= ghostValidatorStake[validationID];
        ghostValidatorStake[validationID] = 0;
    }

    function getValidationIDCount() external view returns (uint256) {
        return validationIDs.length;
    }

    function _mockWarp(bytes32 sourceChainID, bytes memory payload) internal {
        vm.mockCall(
            WARP_PRECOMPILE,
            abi.encodeWithSelector(IWarpMessenger.getVerifiedWarpMessage.selector, uint32(0)),
            abi.encode(
                WarpMessage({
                    sourceChainID: sourceChainID,
                    originSenderAddress: address(0),
                    payload: payload
                }),
                true
            )
        );
    }
}

contract StakingManagerInvariantTest is StdInvariant, Test {
    ERC20TokenStakingManager public stakingManager;
    ValidatorManager public validatorManager;
    ExampleERC20 public token;
    StakingManagerHandler public handler;

    address public constant WARP_PRECOMPILE = 0x0200000000000000000000000000000000000005;

    function setUp() public {
        vm.warp(1_700_000_000);

        vm.mockCall(
            WARP_PRECOMPILE,
            abi.encodeWithSelector(IWarpMessenger.getBlockchainID.selector),
            abi.encode(bytes32(uint256(1)))
        );
        vm.mockCall(
            WARP_PRECOMPILE,
            abi.encodeWithSelector(IWarpMessenger.sendWarpMessage.selector),
            abi.encode(bytes32(uint256(99)))
        );

        token = new ExampleERC20();
        validatorManager = new ValidatorManager(ICMInitializable.Allowed);
        stakingManager = new ERC20TokenStakingManager(ICMInitializable.Allowed);
        ExampleRewardCalculator rewardCalc = new ExampleRewardCalculator(500);

        validatorManager.initialize(
            ValidatorManagerSettings({
                admin: address(stakingManager),
                subnetID: bytes32(uint256(3)),
                churnPeriodSeconds: 1 hours,
                maximumChurnPercentage: 20
            })
        );

        InitialValidator[] memory initVdrs = new InitialValidator[](1);
        bytes memory initBls = new bytes(48);
        initBls[0] = 0xff;
        initVdrs[0] = InitialValidator({
            nodeID: abi.encodePacked(bytes20(uint160(0x9999))),
            blsPublicKey: initBls,
            weight: 100_000_000_000
        });
        ConversionData memory conv = ConversionData({
            subnetID: bytes32(uint256(3)),
            validatorManagerBlockchainID: bytes32(uint256(1)),
            validatorManagerAddress: address(validatorManager),
            initialValidators: initVdrs
        });
        bytes32 convID = sha256(ValidatorMessages.packConversionData(conv));
        vm.mockCall(
            WARP_PRECOMPILE,
            abi.encodeWithSelector(IWarpMessenger.getVerifiedWarpMessage.selector, uint32(0)),
            abi.encode(
                WarpMessage({
                    sourceChainID: bytes32(0),
                    originSenderAddress: address(0),
                    payload: ValidatorMessages.packSubnetToL1ConversionMessage(convID)
                }),
                true
            )
        );
        validatorManager.initializeValidatorSet(conv, 0);

        stakingManager.initialize(
            StakingManagerSettings({
                manager: validatorManager,
                minimumStakeAmount: 100e18,
                maximumStakeAmount: 10_000e18,
                minimumStakeDuration: 1 days,
                minimumDelegationFeeBips: 500,
                maximumStakeMultiplier: 5,
                weightToValueFactor: 1e12,
                rewardCalculator: rewardCalc,
                uptimeBlockchainID: bytes32(uint256(2))
            }),
            token
        );

        handler = new StakingManagerHandler(stakingManager, validatorManager, token);
        targetContract(address(handler));
    }

    function invariant_solvency() public view {
        assertGe(
            token.balanceOf(address(stakingManager)),
            handler.ghostTotalLocked(),
            "StakingManager insolvent: balance < locked principal"
        );
    }

    function invariant_validatorWeightConservation() public view {
        uint256 vCount = handler.getValidationIDCount();
        for (uint256 i = 0; i < vCount; i++) {
            bytes32 vID = handler.validationIDs(i);
            Validator memory vdr = validatorManager.getValidator(vID);
            if (vdr.status != ValidatorStatus.Active) continue;
            uint64 expectedWeight = vdr.startingWeight + handler.ghostValidatorDelegatedWeight(vID);
            assertEq(vdr.weight, expectedWeight, "Validator weight desynced from active delegations");
        }
    }
}
