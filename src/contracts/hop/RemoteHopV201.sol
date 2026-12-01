// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import { IOAppComposer } from "@layerzerolabs/oapp-evm/contracts/oapp/interfaces/IOAppComposer.sol";
import { OptionsBuilder } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oapp/libs/OptionsBuilder.sol";
import { SendParam } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { HopV201, HopMessage } from "src/contracts/hop/HopV201.sol";

// ====================================================================
// |     ______                   _______                             |
// |    / _____________ __  __   / ____(_____  ____ _____  ________   |
// |   / /_  / ___/ __ `| |/_/  / /_  / / __ \/ __ `/ __ \/ ___/ _ \  |
// |  / __/ / /  / /_/ _>  <   / __/ / / / / / /_/ / / / / /__/  __/  |
// | /_/   /_/   \__,_/_/|_|  /_/   /_/_/ /_/\__,_/_/ /_/\___/\___/   |
// |                                                                  |
// ====================================================================
// ========================== RemoteHopV201 ===========================
// ====================================================================

/// @author Frax Finance: https://github.com/FraxFinance
contract RemoteHopV201 is HopV201, IOAppComposer {
    event Hop(address oft, address indexed recipient, uint256 amount);

    constructor() {
        _disableInitializers();
    }

    function initialize(
        uint32 _localEid,
        address _endpoint,
        bytes32 _fraxtalHop,
        uint32 _numDVNs,
        address _EXECUTOR,
        address _DVN,
        address _TREASURY,
        address[] memory _approvedOfts
    ) external initializer {
        __init_HopV201(_localEid, _endpoint, _numDVNs, _EXECUTOR, _DVN, _TREASURY, _approvedOfts);
        _setRemoteHop(FRAXTAL_EID, _fraxtalHop);
    }

    // receive ETH
    receive() external payable {}

    function _generateSendParam(
        uint256 _amountLD,
        HopMessage memory _hopMessage,
        uint128 _composeValue
    ) internal view override returns (SendParam memory sendParam) {
        sendParam.dstEid = FRAXTAL_EID;
        sendParam.amountLD = _amountLD;
        sendParam.minAmountLD = _amountLD;
        if (_hopMessage.dstEid == FRAXTAL_EID && _hopMessage.data.length == 0) {
            // Send directly to Fraxtal, no compose needed
            sendParam.to = _hopMessage.recipient;
        } else {
            sendParam.to = remoteHop(FRAXTAL_EID);

            bytes memory options = OptionsBuilder.newOptions();
            if (_hopMessage.dstGas < 400_000) _hopMessage.dstGas = 400_000;
            uint128 fraxtalGas = 1_000_000;
            if (_hopMessage.dstGas > fraxtalGas && _hopMessage.dstEid == FRAXTAL_EID) fraxtalGas = _hopMessage.dstGas;
            // The value is dropped on the chain that runs the compose. Bound for another remote chain, the hub
            // runs only the forwarding compose and pays the second leg, value included, from its own balance.
            uint128 fraxtalValue = _hopMessage.dstEid == FRAXTAL_EID ? _composeValue : 0;
            options = OptionsBuilder.addExecutorLzComposeOption(options, 0, fraxtalGas, fraxtalValue);
            sendParam.extraOptions = options;

            sendParam.composeMsg = _encodeHopMessage(_hopMessage, _composeValue);
        }
    }

    /// @notice Handles incoming composed messages from LayerZero.
    /// @dev Decodes the message payload to perform a token swap.
    ///      This method expects the encoded compose message to contain the swap amount and recipient address.
    /// @dev source: https://docs.layerzero.network/v2/developers/evm/protocol-gas-settings/options#lzcompose-option
    /// @param _oft The address of the originating OApp/Token.
    /// @param /*_guid*/ The globally unique identifier of the message
    /// @param _message The encoded message content in the format of the OFTComposeMsgCodec.
    /// @param /*Executor*/ Executor address
    /// @param /*Executor Data*/ Additional data for checking for a specific executor
    function lzCompose(
        address _oft,
        bytes32,
        /*_guid*/
        bytes calldata _message,
        address,
        /*Executor*/
        bytes calldata /*Executor Data*/
    ) external payable override {
        (bool isTrustedHopMessage, bool isDuplicateMessage) = _validateComposeMessage(_oft, _message);
        if (isDuplicateMessage) return;

        // Extract the composed message from the delivered message using the MsgCodec
        (HopMessage memory hopMessage, uint128 composeValue) = _decodeHopMessage(
            OFTComposeMsgCodec.composeMsg(_message)
        );
        uint256 amountLD = OFTComposeMsgCodec.amountLD(_message);

        // An untrusted hop message means that the composer on the source chain is not the RemoteHop.  When the composer
        // is not the RemoteHop, they can craft any arbitrary HopMessage.  In these cases, overwrite the srcEid and sender
        // to ensure the HopMessage data is legitimate when passed to IHopComposer.hopCompose().
        if (!isTrustedHopMessage) {
            hopMessage.srcEid = OFTComposeMsgCodec.srcEid(_message);
            hopMessage.sender = OFTComposeMsgCodec.composeFrom(_message);
        }

        _deliverCompose({ _oft: _oft, _amount: amountLD, _hopMessage: hopMessage, _composeValue: composeValue });

        emit Hop(_oft, address(uint160(uint256(hopMessage.recipient))), amountLD);
    }
}
