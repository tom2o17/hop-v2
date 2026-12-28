// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @notice Sends that carry native value to the destination composer. The value is encoded in the hop message,
///         delivered by the LayerZero executor as the lzCompose msg.value, and forwarded by the destination hop to
///         IHopComposerPayable.hopCompose. The destination hop reverts a delivery that brings less than the encoded
///         value, which leaves the compose retryable.
/// @dev Any route is supported. A remote to remote send is forwarded by the Fraxtal hub, which pays the second leg
///      and the value from its balance; quoteWithComposeValue() at the source includes both, plus a 1% premium on
///      the value.
interface IHopComposeValue {
    function sendOFTWithComposeValue(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) external payable;

    function quoteWithComposeValue(
        address _oft,
        uint32 _dstEid,
        bytes32 _recipient,
        uint256 _amountLD,
        uint128 _dstGas,
        bytes memory _data,
        uint128 _composeValue
    ) external view returns (uint256 fee);
}
