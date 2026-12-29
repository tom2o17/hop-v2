pragma solidity ^0.8.0;

import { AccessControlEnumerableUpgradeable } from "@openzeppelin/contracts-upgradeable/access/extensions/AccessControlEnumerableUpgradeable.sol";
import { SafeERC20 } from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { Math } from "@openzeppelin/contracts/utils/math/Math.sol";

import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import { IMessagingComposer } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessagingComposer.sol";

import { ILayerZeroDVN } from "src/contracts/interfaces/ILayerZeroDVN.sol";
import { ILayerZeroTreasury } from "src/contracts/interfaces/ILayerZeroTreasury.sol";
import { IExecutor } from "src/contracts/interfaces/IExecutor.sol";

import { SendParam, MessagingFee, IOFT } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { IOFT2 } from "src/contracts/interfaces/IOFT2.sol";
import { IHopV201, HopMessage, FeeMultipliers } from "src/contracts/interfaces/IHopV201.sol";
import { IHopComposer } from "src/contracts/interfaces/IHopComposer.sol";
import { IHopComposerPayable } from "src/contracts/interfaces/IHopComposerPayable.sol";
import { IHopComposeValue, ComposeValueConfig } from "src/contracts/interfaces/IHopComposeValue.sol";

/// @notice HopV201 is nearly identical to HopV2 except for the recover/recoverERC20()/recoverETH and feeMultipliers functions.
contract HopV201 is AccessControlEnumerableUpgradeable, IHopV201, IHopComposeValue {
    uint32 internal constant FRAXTAL_EID = 30_255;
    /// @dev keccak256("PAUSER_ROLE")
    bytes32 public constant PAUSER_ROLE = 0x65d7a28e3265b37a6474929f336521b332c1681b933f6cb9f3376673440d862a;
    /// @dev keccak256("RECOVER_ETH_ROLE")
    bytes32 public constant RECOVER_ETH_ROLE = 0xfedd0e52ab05da04684e0bc204015ae57756f9c216de6f3af64eea1589a09b0e;
    /// @dev 10_000 = 100% (1x), 1 = 0.01%
    uint256 internal constant BPS = 10_000;

    struct HopV2Storage {
        /// @dev EID of this chain
        uint32 localEid;
        /// @dev LZ endpoint on this chain
        address endpoint;
        /// @dev Admin-controlled boolean to pause hops
        bool paused;
        /// @dev Mapping to validate only trusted OFTs
        mapping(address oft => bool isApproved) approvedOft;
        /// @dev Mapping to track messages to prevent replays / duplicate messages
        mapping(bytes32 message => bool isProcessed) messageProcessed;
        /// @dev Mapping to track the Hop on a remote chain
        mapping(uint32 eid => bytes32 hop) remoteHop;
        /// @dev number of DVNs used to verify a message
        uint32 numDVNs;
        /// @dev Hop fee charged to users to use the Hop service
        uint256 hopFee; // 10_000 based so 1 = 0.01%
        /// @dev Configuration of executor options by chain EID
        mapping(uint32 eid => bytes options) executorOptions;
        /// @dev Address of LZ executor
        address EXECUTOR;
        /// @dev Address of LZ DVN
        address DVN;
        /// @dev Address of LZ treasury
        address TREASURY;
        /// @dev Multipliers applied to the quoteHop fee components per remote EID (10_000 = 1x, 0 = unset = 1x)
        mapping(uint32 eid => FeeMultipliers multipliers) feeMultipliers;
        /// @dev Price and per-send cap of compose value on remote to remote sends, per remote EID (unset = refused)
        mapping(uint32 eid => ComposeValueConfig config) composeValueConfig;
    }

    // keccak256(abi.encode(uint256(keccak256("frax.storage.HopV2")) - 1)) & ~bytes32(uint256(0xff))
    bytes32 private constant HopV2StorageLocation = 0x6f2b5e4a4e4e1ee6e84aeabd150e6bcb39c4b05494d47809c3cd3d998f859100;

    function _getHopV2Storage() private pure returns (HopV2Storage storage $) {
        assembly {
            $.slot := HopV2StorageLocation
        }
    }

    event SendOFT(address oft, address indexed sender, uint32 indexed dstEid, bytes32 indexed to, uint256 amount);
    event MessageHash(address oft, uint32 indexed srcEid, uint64 indexed nonce, bytes32 indexed composeFrom);
    event RecoveredERC20(address token, uint256 amount);
    event RecoveredETH(uint256 amount);
    event ComposeValueConfigSet(uint32 indexed eid, uint64 multiplier, uint128 maxValue);

    error InvalidOFT();
    error ZeroRecipient();
    error HopPaused();
    error NotEndpoint();
    error NotAuthorized();
    error InsufficientFee();
    error RefundFailed();
    error RecoverFailed();
    error LengthMismatch();
    error ComposeNotPending();
    error ComposeValueUnsupported();
    error InsufficientComposeValue();
    error ComposeValueRouteNotSet(uint32 dstEid);
    error ComposeValueAboveMax(uint256 composeValue, uint256 maxValue);

    modifier onlyAuthorized() {
        if (!(hasRole(DEFAULT_ADMIN_ROLE, msg.sender) || hasRole(PAUSER_ROLE, msg.sender))) {
            revert NotAuthorized();
        }
        _;
    }

    constructor() {
        _disableInitializers();
    }

    function version() external pure returns (string memory) {
        return "2.0.3";
    }

    function __init_HopV201(
        uint32 _localEid,
        address _endpoint,
        uint32 _numDVNs,
        address _EXECUTOR,
        address _DVN,
        address _TREASURY,
        address[] memory _approvedOfts
    ) internal onlyInitializing {
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);

        HopV2Storage storage $ = _getHopV2Storage();
        $.localEid = _localEid;
        $.endpoint = _endpoint;
        for (uint256 i = 0; i < _approvedOfts.length; i++) {
            $.approvedOft[_approvedOfts[i]] = true;
        }
        $.numDVNs = _numDVNs;
        $.EXECUTOR = _EXECUTOR;
        $.DVN = _DVN;
        $.TREASURY = _TREASURY;
    }

    // Public methods

    /// @notice Send an OFT to a destination without encoded data
    /// @param _oft Address of OFT
    /// @param _dstEid Destination EID
    /// @param _recipient bytes32 representation of recipient
    /// @param _amountLD Amount of OFT to send
    function sendOFT(address _oft, uint32 _dstEid, bytes32 _recipient, uint256 _amountLD) external payable {
        sendOFT(_oft, _dstEid, _recipient, _amountLD, 0, "");
    }

    /// @notice Send an OFT to a destination with encoded data
    /// @dev Check the FraxtalHopV2.remoteHop(_dstEid) to ensure the destination chain is supported.  If the destination
    ///      is not supported, tokens/messages would be stuck on Fraxtal and require a team intervention to recover.
    /// @param _oft Address of OFT
    /// @param _dstEid Destination EID
    /// @param _recipient bytes32 representation of recipient
    /// @param _amountLD Amount of OFT to send
    /// @param _data Encoded data to pass
    function sendOFT(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data
    ) public payable {
        _sendOFT(_oft, _dstEid, _recipient, _amountLD, _dstGas, _data, 0);
    }

    /// @notice Send an OFT with encoded data and native value for the destination composer
    /// @dev The value is encoded in the hop message, so it is covered by the DVN verification, and reaches the
    ///      recipient as the msg.value of IHopComposerPayable.hopCompose. The destination hop refuses a delivery
    ///      that brings less than the encoded value, so an lzCompose executed with no value reverts and stays
    ///      retryable at the endpoint. A remote to remote send goes through the Fraxtal hub, which pays the second
    ///      leg including the value; quoteWithComposeValue() charges for it at the source. Such a send needs a
    ///      composeValueConfig for the destination and is capped by its maxValue. The executor also caps the native
    ///      amount per message (quote reverts above it).
    /// @param _composeValue Native amount, in the destination chain's gas token, to deliver with the compose
    function sendOFTWithComposeValue(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) external payable {
        _sendOFT(_oft, _dstEid, _recipient, _amountLD, _dstGas, _data, _composeValue);
    }

    function _sendOFT(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) internal virtual {
        // Reject a recipient that truncates to the zero address: the send would be
        // accepted here and then burn or strand the tokens on the destination, where
        // only an admin could recover them. Checked on the narrowed address so a
        // bytes32 with non-zero upper bits is caught too, and before any token is
        // pulled so the caller keeps their funds.
        if (address(uint160(uint256(_recipient))) == address(0)) revert ZeroRecipient();
        HopV2Storage storage $ = _getHopV2Storage();
        if ($.paused) revert HopPaused();
        if (!$.approvedOft[_oft]) revert InvalidOFT();
        _checkComposeValue({ _data: _data, _composeValue: _composeValue });

        // generate hop message
        HopMessage memory hopMessage = HopMessage({
            srcEid: $.localEid,
            dstEid: _dstEid,
            dstGas: _dstGas,
            sender: bytes32(uint256(uint160(msg.sender))),
            recipient: _recipient,
            data: _data
        });

        // Transfer the OFT token to the hop. Clean off dust for the sender that would otherwise be lost through LZ.
        _amountLD = removeDust(_oft, _amountLD);
        if (_amountLD > 0) SafeERC20.safeTransferFrom(IERC20(IOFT(_oft).token()), msg.sender, address(this), _amountLD);

        uint256 sendFee;
        if (_dstEid == $.localEid) {
            // Sending from src => src - no LZ send needed, the caller pays only the compose value
            sendFee = _composeValue;
            _sendLocal({ _oft: _oft, _amount: _amountLD, _hopMessage: hopMessage, _value: _composeValue });
        } else {
            sendFee = _sendToDestination({
                _oft: _oft,
                _amountLD: _amountLD,
                _isTrustedHopMessage: true,
                _hopMessage: hopMessage,
                _composeValue: _composeValue
            });
        }

        // Validate the msg.value
        _handleMsgValue(sendFee);

        emit SendOFT(_oft, msg.sender, _dstEid, _recipient, _amountLD);
    }

    // Helper functions

    /// @notice Get the gas cost estimate of going from this chain to a destination chain
    /// @param _oft Address of OFT to send
    /// @param _dstEid Destination EID
    /// @param _recipient Address of recipient upon destination
    /// @param _amount Amount to transfer (dust will be removed)
    /// @param _dstGas Amount of gas to forward to the destination
    /// @param _data Encoded data to pass to the destination
    function quote(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amount,
        uint128 _dstGas,
        bytes memory _data
    ) public view returns (uint256) {
        return quoteWithComposeValue(_oft, _dstEid, _recipient, _amount, _dstGas, _data, 0);
    }

    /// @notice quote() for sendOFTWithComposeValue(): includes the executor's charge for delivering _composeValue
    function quoteWithComposeValue(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amount,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) public view returns (uint256) {
        // Same recipient and value checks as sendOFT, so the quote and the send agree on these inputs.
        if (address(uint160(uint256(_recipient))) == address(0)) revert ZeroRecipient();
        _checkComposeValue({ _data: _data, _composeValue: _composeValue });
        uint32 localEid_ = localEid();
        if (_dstEid == localEid_) return _composeValue;

        // generate hop message
        HopMessage memory hopMessage = HopMessage({
            srcEid: localEid_,
            dstEid: _dstEid,
            dstGas: _dstGas,
            sender: bytes32(uint256(uint160(msg.sender))),
            recipient: _recipient,
            data: _data
        });

        SendParam memory sendParam = _generateSendParam({
            _amountLD: removeDust(_oft, _amount),
            _hopMessage: hopMessage,
            _composeValue: _composeValue
        });
        MessagingFee memory fee = IOFT(_oft).quoteSend(sendParam, false);
        uint256 hopFeeOnFraxtal = (_dstEid == FRAXTAL_EID || localEid_ == FRAXTAL_EID)
            ? 0
            : _quoteHop(_dstEid, _dstGas, _data, _composeValue);
        return fee.nativeFee + hopFeeOnFraxtal;
    }

    /// @notice Get a gas cost estimate of executing a hop on Fraxtal to a destination chain
    /// @param _dstEid Destination EID
    /// @param _dstGas Amount of gas to forward to the destination
    /// @param _data Encoded data to pass to the destination
    function quoteHop(uint32 _dstEid, uint128 _dstGas, bytes memory _data) public view override returns (uint256) {
        return _quoteHop(_dstEid, _dstGas, _data, 0);
    }

    /// @dev quoteHop() plus the charge for delivering _composeValue with the destination compose. Only a remote to
    ///      remote send reaches this with a value: quoteWithComposeValue() and _sendToDestination() both skip the hop
    ///      fee when either end is Fraxtal, so they charge the same amount and refuse the same values.
    function _quoteHop(
        uint32 _dstEid,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) internal view returns (uint256 finalFee) {
        HopV2Storage storage $ = _getHopV2Storage();
        if (_composeValue != 0) {
            ComposeValueConfig memory config = $.composeValueConfig[_dstEid];
            if (config.multiplier == 0) revert ComposeValueRouteNotSet(_dstEid);
            if (_composeValue > config.maxValue) revert ComposeValueAboveMax(_composeValue, config.maxValue);
        }
        FeeMultipliers memory multipliers = $.feeMultipliers[_dstEid];

        uint256 dvnFee = ILayerZeroDVN($.DVN).getFee(_dstEid, 5, address(this), "");
        if (multipliers.dvn != 0) dvnFee = (dvnFee * multipliers.dvn) / BPS;
        bytes memory options = $.executorOptions[_dstEid];
        if (options.length == 0) options = hex"01001101000000000000000000000000000493E0";
        // msg length = OFTCore._buildMsgAndOptions() =>
        //                OFTMsgCodec.encode() =>
        //                  abi.encodePacked(_sendTo, _amountShared, addressToBytes32(msg.sender), _composeMsg)
        // _sendTo = 32, _amountShared = 8 (uint64), addressToBytes32(msg.sender) = 32,
        // _composeMsg = 288 (abi.encode(HopMessage(0,0,0,bytes32(0),bytes32(0),new bytes(1)))) + _data.length
        // total = 32 + 8 + 32 + 288 + _data.length = 360 + _data.length
        // A compose value adds one word: abi.encode(hopMessage, composeValue)
        uint256 msgLength = 360 + _data.length + (_composeValue == 0 ? 0 : 32);
        uint256 executorFee;
        uint256 valueFee;
        if (_data.length != 0) {
            if (_dstGas < 400_000) _dstGas = 400_000;
            bytes memory gasOptions = abi.encodePacked(options, hex"010013030000", _dstGas);
            executorFee = IExecutor($.EXECUTOR).getFee(_dstEid, address(this), msgLength, gasOptions);
            if (_composeValue != 0) {
                // Same compose option with the value: length 35 = type (1) + index (2) + gas (16) + value (16).
                // The difference is the executor's charge for the value alone.
                bytes memory valueOptions = abi.encodePacked(options, hex"010023030000", _dstGas, _composeValue);
                valueFee = IExecutor($.EXECUTOR).getFee(_dstEid, address(this), msgLength, valueOptions) - executorFee;
                valueFee = _priceComposeValue(_dstEid, valueFee);
            }
        } else {
            executorFee = IExecutor($.EXECUTOR).getFee(_dstEid, address(this), msgLength, options);
        }
        if (multipliers.executor != 0) executorFee = (executorFee * multipliers.executor) / BPS;
        uint256 totalFee = dvnFee * $.numDVNs + executorFee;
        uint256 treasuryFee = ILayerZeroTreasury($.TREASURY).getFee(address(this), _dstEid, totalFee, false);
        if (multipliers.treasury != 0) treasuryFee = (treasuryFee * multipliers.treasury) / BPS;
        finalFee = totalFee + treasuryFee;
        finalFee = (finalFee * (BPS + $.hopFee)) / BPS + valueFee;
    }

    /// @dev What a remote to remote send pays for its compose value, from the local executor's charge for that value.
    ///      The hub pays the value in FRAX at the Fraxtal executor's rate, so the local charge is scaled by the
    ///      destination's composeValueConfig multiplier. feeMultipliers are not applied: they calibrate the gas part
    ///      of the fee, and the value is a transfer the hub pays in full. Both divisions round up.
    function _priceComposeValue(uint32 _dstEid, uint256 _executorValueFee) internal view returns (uint256 valueFee) {
        HopV2Storage storage $ = _getHopV2Storage();
        valueFee = Math.ceilDiv(_executorValueFee * $.composeValueConfig[_dstEid].multiplier, BPS);
        valueFee += ILayerZeroTreasury($.TREASURY).getFee(address(this), _dstEid, valueFee, false);
        valueFee = Math.ceilDiv(valueFee * (BPS + $.hopFee), BPS);
    }

    /// @notice Remove the dust amount of OFT so that the message passed is the message received
    function removeDust(address oft, uint256 _amountLD) public view returns (uint256) {
        uint256 decimalConversionRate = IOFT2(oft).decimalConversionRate();
        return (_amountLD / decimalConversionRate) * decimalConversionRate;
    }

    // internal methods

    /// @dev Final delivery of an lzCompose on this chain. lzCompose is permissionless, so anyone can execute it with
    ///      any msg.value: refuse less than the value encoded in the hop message. The revert leaves the compose queued
    ///      at the endpoint for a retry with the value. Exactly the encoded value is forwarded; any excess stays on the
    ///      hop (recoverable by RECOVER_ETH_ROLE), as there is no refund address: msg.sender is the endpoint and the
    ///      executor's own option carries the exact value.
    function _deliverCompose(
        address _oft,
        uint256 _amount,
        HopMessage memory _hopMessage,
        uint128 _composeValue
    ) internal {
        if (msg.value < _composeValue) revert InsufficientComposeValue();
        _sendLocal({ _oft: _oft, _amount: _amount, _hopMessage: _hopMessage, _value: _composeValue });
    }

    /// @dev Encode the hop message for the compose payload. Without value the encoding is unchanged from earlier
    ///      versions. With value it is abi.encode(hopMessage, composeValue): decoders that read only (HopMessage)
    ///      follow the leading offset and still decode the message.
    function _encodeHopMessage(
        HopMessage memory _hopMessage,
        uint128 _composeValue
    ) internal pure returns (bytes memory) {
        if (_composeValue == 0) return abi.encode(_hopMessage);
        return abi.encode(_hopMessage, _composeValue);
    }

    /// @dev Decode a compose payload written by _encodeHopMessage, telling the two forms apart by the leading offset
    ///      (0x20 for (HopMessage), 0x40 for (HopMessage, uint128)).
    function _decodeHopMessage(
        bytes memory _encoded
    ) internal pure returns (HopMessage memory hopMessage, uint128 composeValue) {
        uint256 head;
        if (_encoded.length >= 32) {
            assembly {
                head := mload(add(_encoded, 32))
            }
        }
        if (head == 0x40) return abi.decode(_encoded, (HopMessage, uint128));
        hopMessage = abi.decode(_encoded, (HopMessage));
    }

    /// @dev Send the OFT and execute hopCompose on this chain (locally)
    /// @param _value Native value to forward with the compose. Without data there is no compose and the value stays
    ///               on the hop, as any lzCompose value always has.
    function _sendLocal(address _oft, uint256 _amount, HopMessage memory _hopMessage, uint256 _value) internal {
        // transfer the OFT to the recipient
        address recipient = address(uint160(uint256(_hopMessage.recipient)));
        if (_amount > 0) SafeERC20.safeTransfer(IERC20(IOFT(_oft).token()), recipient, _amount);

        // call the compose if there is data
        if (_hopMessage.data.length != 0) {
            if (_value == 0) {
                // Non-payable composers keep working: no value, the same call as before
                IHopComposer(recipient).hopCompose({
                    _srcEid: _hopMessage.srcEid,
                    _sender: _hopMessage.sender,
                    _oft: _oft,
                    _amount: _amount,
                    _data: _hopMessage.data
                });
            } else {
                IHopComposerPayable(recipient).hopCompose{ value: _value }({
                    _srcEid: _hopMessage.srcEid,
                    _sender: _hopMessage.sender,
                    _oft: _oft,
                    _amount: _amount,
                    _data: _hopMessage.data
                });
            }
        }
    }

    /// @dev Send the OFT to execute hopCompose on a destination chain
    function _sendToDestination(
        address _oft,
        uint256 _amountLD,
        bool _isTrustedHopMessage,
        HopMessage memory _hopMessage,
        uint128 _composeValue
    ) internal returns (uint256) {
        // generate sendParam
        SendParam memory sendParam = _generateSendParam({
            _amountLD: removeDust(_oft, _amountLD),
            _hopMessage: _hopMessage,
            _composeValue: _composeValue
        });

        MessagingFee memory fee;
        if (_isTrustedHopMessage) {
            // Executes in:
            // - sendOFT()
            // - Fraxtal lzCompose() when remote hop is sender
            fee = IOFT(_oft).quoteSend(sendParam, false);
        } else {
            // Executes when:
            // - Fraxtal lzCompose() from unregistered sender
            fee.nativeFee = msg.value;
        }

        // Send the OFT to the recipient
        if (_amountLD > 0) SafeERC20.forceApprove(IERC20(IOFT(_oft).token()), _oft, _amountLD);
        IOFT(_oft).send{ value: fee.nativeFee }(sendParam, fee, address(this));

        // Return the total amount charged in the send.  On fraxtal, this is only the native fee as there is no hop needed.
        uint256 hopFeeOnFraxtal = (_hopMessage.dstEid == FRAXTAL_EID || localEid() == FRAXTAL_EID)
            ? 0
            : _quoteHop(_hopMessage.dstEid, _hopMessage.dstGas, _hopMessage.data, _composeValue);
        return fee.nativeFee + hopFeeOnFraxtal;
    }

    /// @dev Check the incoming message integrity
    function _validateComposeMessage(
        address _oft,
        bytes calldata _message
    ) internal returns (bool isTrustedHopMessage, bool isDuplicateMessage) {
        HopV2Storage storage $ = _getHopV2Storage();

        if (msg.sender != $.endpoint) revert NotEndpoint();
        if ($.paused) revert HopPaused();
        if (!$.approvedOft[_oft]) revert InvalidOFT();

        // Decode message
        uint32 srcEid = OFTComposeMsgCodec.srcEid(_message);
        bytes32 composeFrom = OFTComposeMsgCodec.composeFrom(_message);
        uint64 nonce = OFTComposeMsgCodec.nonce(_message);

        // Encode the unique message data to prevent replays
        bytes32 messageHash = keccak256(abi.encode(_oft, srcEid, nonce, composeFrom));

        // True if the composer is a registered RemoteHop, otherwise false
        isTrustedHopMessage = $.remoteHop[srcEid] == composeFrom;

        if ($.messageProcessed[messageHash]) {
            // The message is a duplicate, we end execution early
            return (isTrustedHopMessage, true);
        } else {
            // We process the message and continue execution
            $.messageProcessed[messageHash] = true;
            emit MessageHash(_oft, srcEid, nonce, composeFrom);
            return (isTrustedHopMessage, false);
        }
    }

    /// @dev Compose value is delivered with the destination compose, so it needs data to compose with
    function _checkComposeValue(bytes memory _data, uint128 _composeValue) internal pure {
        if (_composeValue != 0 && _data.length == 0) revert ComposeValueUnsupported();
    }

    /// @dev Check the msg value of the tx
    function _handleMsgValue(uint256 _sendFee) internal {
        if (msg.value < _sendFee) {
            revert InsufficientFee();
        } else if (msg.value > _sendFee) {
            // refund redundant fee to sender
            (bool success, ) = payable(msg.sender).call{ value: msg.value - _sendFee }("");
            if (!success) revert RefundFailed();
        }
    }

    // Admin functions
    function pauseOn() external onlyAuthorized {
        HopV2Storage storage $ = _getHopV2Storage();
        $.paused = true;
    }

    function pauseOff() external onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.paused = false;
    }

    function setApprovedOft(address _oft, bool _isApproved) external onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.approvedOft[_oft] = _isApproved;
    }

    function setRemoteHop(uint32 _eid, address _remoteHop) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setRemoteHop(_eid, bytes32(uint256(uint160(_remoteHop))));
    }

    function setRemoteHop(uint32 _eid, bytes32 _remoteHop) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setRemoteHop(_eid, _remoteHop);
    }

    function _setRemoteHop(uint32 _eid, bytes32 _remoteHop) internal {
        HopV2Storage storage $ = _getHopV2Storage();
        $.remoteHop[_eid] = _remoteHop;
    }

    function setNumDVNs(uint32 _numDVNs) public onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.numDVNs = _numDVNs;
    }

    function setHopFee(uint256 _hopFee) public onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.hopFee = _hopFee;
    }

    /// @notice Set the multipliers applied to the DVN, executor and treasury fees in quoteHop for a remote EID
    /// @dev 10_000 based so 10_000 = 1x; 0 = unset = 1x
    function setFeeMultipliers(
        uint32 _eid,
        uint64 _dvn,
        uint64 _executor,
        uint64 _treasury
    ) public override onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.feeMultipliers[_eid] = FeeMultipliers({ dvn: _dvn, executor: _executor, treasury: _treasury });
    }

    /// @notice Set the quoteHop fee multipliers for multiple remote EIDs at once
    /// @dev 10_000 based so 10_000 = 1x; 0 = unset = 1x
    function setFeeMultipliersBatch(
        uint32[] calldata _eids,
        FeeMultipliers[] calldata _multipliers
    ) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_eids.length != _multipliers.length) revert LengthMismatch();
        HopV2Storage storage $ = _getHopV2Storage();
        for (uint256 i = 0; i < _eids.length; i++) {
            $.feeMultipliers[_eids[i]] = _multipliers[i];
        }
    }

    /// @inheritdoc IHopComposeValue
    function setComposeValueConfig(
        uint32 _eid,
        uint64 _multiplier,
        uint128 _maxValue
    ) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        _setComposeValueConfig(_eid, ComposeValueConfig({ multiplier: _multiplier, maxValue: _maxValue }));
    }

    /// @inheritdoc IHopComposeValue
    function setComposeValueConfigBatch(
        uint32[] calldata _eids,
        ComposeValueConfig[] calldata _configs
    ) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        if (_eids.length != _configs.length) revert LengthMismatch();
        for (uint256 i = 0; i < _eids.length; i++) {
            _setComposeValueConfig(_eids[i], _configs[i]);
        }
    }

    function _setComposeValueConfig(uint32 _eid, ComposeValueConfig memory _config) internal {
        HopV2Storage storage $ = _getHopV2Storage();
        $.composeValueConfig[_eid] = _config;
        emit ComposeValueConfigSet(_eid, _config.multiplier, _config.maxValue);
    }

    function setExecutorOptions(uint32 eid, bytes memory _options) public onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        $.executorOptions[eid] = _options;
    }

    /// @param _tokenAddress The token to recover
    /// @param _tokenAmount The amount to recover
    function recoverERC20(address _tokenAddress, uint256 _tokenAmount) external override onlyRole(DEFAULT_ADMIN_ROLE) {
        // Recovered tokens are always sent to the caller
        SafeERC20.safeTransfer(IERC20(_tokenAddress), msg.sender, _tokenAmount);
        emit RecoveredERC20(_tokenAddress, _tokenAmount);
    }

    /// @param _ethAmount The amount to recover
    function recoverETH(uint256 _ethAmount) external override onlyRole(RECOVER_ETH_ROLE) {
        // Recovered ETH is always sent to the caller
        (bool success, ) = msg.sender.call{ value: _ethAmount }("");
        if (!success) revert RecoverFailed();
        emit RecoveredETH(_ethAmount);
    }

    /// @notice Retire a compose that is still queued at the endpoint for this hop: its later execution
    ///         returns early without moving funds. Use it before recovering the principal of a compose
    ///         that can never succeed, so the recovered funds cannot also be paid out.
    /// @dev `_message` must be the exact bytes the endpoint holds as pending for (`_oft`, this hop, `_guid`,
    ///      `_index`), and the replay key is derived from it. A compose that was never queued or has already
    ///      been delivered reverts `ComposeNotPending`, so a mark cannot pre-empt a future message.
    /// @param _oft OFT that queued the compose (the endpoint's `from`)
    /// @param _guid LayerZero GUID of the message
    /// @param _index Compose index of the message
    /// @param _message Composed message as queued (`OFTComposeMsgCodec` format)
    function setMessageProcessed(
        address _oft,
        bytes32 _guid,
        uint16 _index,
        bytes calldata _message
    ) external onlyRole(DEFAULT_ADMIN_ROLE) {
        HopV2Storage storage $ = _getHopV2Storage();
        if (IMessagingComposer($.endpoint).composeQueue(_oft, address(this), _guid, _index) != keccak256(_message)) {
            revert ComposeNotPending();
        }

        uint32 srcEid = OFTComposeMsgCodec.srcEid(_message);
        uint64 nonce = OFTComposeMsgCodec.nonce(_message);
        bytes32 composeFrom = OFTComposeMsgCodec.composeFrom(_message);
        $.messageProcessed[keccak256(abi.encode(_oft, srcEid, nonce, composeFrom))] = true;
        emit MessageHash(_oft, srcEid, nonce, composeFrom);
    }

    // Storage views
    function localEid() public view returns (uint32) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.localEid;
    }

    function endpoint() external view returns (address) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.endpoint;
    }

    function paused() public view returns (bool) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.paused;
    }

    function approvedOft(address oft) external view returns (bool isApproved) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.approvedOft[oft];
    }

    function messageProcessed(bytes32 message) external view returns (bool isProcessed) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.messageProcessed[message];
    }

    function remoteHop(uint32 eid) public view returns (bytes32 hop) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.remoteHop[eid];
    }

    function numDVNs() external view returns (uint32) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.numDVNs;
    }

    function hopFee() external view returns (uint256) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.hopFee;
    }

    function feeMultipliers(uint32 eid) external view returns (FeeMultipliers memory) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.feeMultipliers[eid];
    }

    /// @inheritdoc IHopComposeValue
    function composeValueConfig(uint32 _eid) external view override returns (ComposeValueConfig memory) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.composeValueConfig[_eid];
    }

    function executorOptions(uint32 eid) external view returns (bytes memory) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.executorOptions[eid];
    }

    function EXECUTOR() external view returns (address) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.EXECUTOR;
    }

    function DVN() external view returns (address) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.DVN;
    }

    function TREASURY() external view returns (address) {
        HopV2Storage storage $ = _getHopV2Storage();
        return $.TREASURY;
    }

    // virtual functions to override
    function _generateSendParam(
        uint256 _amountLD,
        HopMessage memory _hopMessage,
        uint128 _composeValue
    ) internal view virtual returns (SendParam memory) {}
}
