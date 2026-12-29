// SPDX-License-Identifier: MIT
pragma solidity ^0.8.0;

/// @dev Pricing of compose value on remote to remote sends to one destination.
struct ComposeValueConfig {
    /// @dev Scales the source executor's charge for the value up or down to what the Fraxtal hub pays for it on the
    ///      second leg. 10_000 = 1x. 0 = unset, and the destination refuses value.
    uint64 multiplier;
    /// @dev Highest value per send, in the destination chain's gas token
    uint128 maxValue;
}

/// @notice Sends that carry native value to the destination composer. The value is encoded in the hop message,
///         delivered by the LayerZero executor as the lzCompose msg.value, and forwarded by the destination hop to
///         IHopComposerPayable.hopCompose. The destination hop reverts a delivery that brings less than the encoded
///         value, which leaves the compose retryable.
/// @dev A remote to remote send is forwarded by the Fraxtal hub, which pays the second leg and the value from its
///      balance, and quoteWithComposeValue() at the source charges for both. The value is priced and capped per
///      destination by composeValueConfig, and refused where that is unset. Sends to or from Fraxtal do not use it.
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

    /// @notice Set the price and the per-send cap of compose value on remote to remote sends to a remote EID
    /// @dev The cap bounds a single send. It does not bound the total value sent over time.
    /// @param _eid Destination EID
    /// @param _multiplier 10_000 based so 10_000 = 1x; 0 = unset = value to this destination is refused
    /// @param _maxValue Highest value per send, in the destination chain's gas token
    function setComposeValueConfig(uint32 _eid, uint64 _multiplier, uint128 _maxValue) external;

    /// @notice setComposeValueConfig() for multiple remote EIDs at once
    function setComposeValueConfigBatch(uint32[] calldata _eids, ComposeValueConfig[] calldata _configs) external;

    /// @notice Price and per-send cap of compose value on remote to remote sends to a remote EID
    function composeValueConfig(uint32 _eid) external view returns (ComposeValueConfig memory);
}
