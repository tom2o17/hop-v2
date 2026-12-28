// SPDX-License-Identifier: UNLICENSED
pragma solidity ^0.8.19;

import "frax-std/FraxTest.sol";
import { IERC20 } from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import { OFTComposeMsgCodec } from "@layerzerolabs/oft-evm/contracts/libs/OFTComposeMsgCodec.sol";
import { IMessagingComposer } from "@layerzerolabs/lz-evm-protocol-v2/contracts/interfaces/IMessagingComposer.sol";
import { FraxtalHopV201 } from "src/contracts/hop/FraxtalHopV201.sol";
import { RemoteHopV201 } from "src/contracts/hop/RemoteHopV201.sol";
import { HopV201 } from "src/contracts/hop/HopV201.sol";
import { HopMessage } from "src/contracts/interfaces/IHopV201.sol";
import { SendParam, IOFT } from "@fraxfinance/layerzero-v2-upgradeable/oapp/contracts/oft/interfaces/IOFT.sol";
import { IHopComposer } from "src/contracts/interfaces/IHopComposer.sol";

/// @dev Records what the hop delivered, including the compose value.
contract PayableComposer {
    uint256 public lastValue;
    uint256 public lastAmount;
    uint32 public lastSrcEid;
    bytes32 public lastSender;

    function hopCompose(uint32 _srcEid, bytes32 _sender, address, uint256 _amount, bytes memory) external payable {
        lastValue = msg.value;
        lastAmount = _amount;
        lastSrcEid = _srcEid;
        lastSender = _sender;
    }
}

/// @dev A composer written against the current, non-payable IHopComposer.
contract NonPayableComposer is IHopComposer {
    uint256 public calls;

    function hopCompose(uint32, bytes32, address, uint256, bytes memory) external {
        ++calls;
    }
}

interface IExecutorFee {
    function getFee(
        uint32 _dstEid,
        address _sender,
        uint256 _calldataSize,
        bytes calldata _options
    ) external view returns (uint256);
}

interface IProxyAdmin {
    function owner() external view returns (address);
    function upgradeAndCall(address proxy, address implementation, bytes memory data) external payable;
}

abstract contract ComposeValueForkBase is FraxTest {
    uint32 internal constant FRAXTAL_EID = 30_255;
    uint32 internal constant ETHEREUM_EID = 30_101;
    uint32 internal constant BASE_EID = 30_184;
    bytes32 internal constant PACKET_SENT = keccak256("PacketSent(bytes,bytes,address)");

    /// @dev Upgrades a live hop proxy in place through its ProxyAdmin, as the multisig would.
    function _upgrade(address _proxy, address _implementation) internal {
        IProxyAdmin admin = IProxyAdmin(address(uint160(uint256(vm.load(_proxy, ADMIN_SLOT)))));
        vm.prank(admin.owner());
        admin.upgradeAndCall(_proxy, _implementation, "");
        assertEq(HopV201(payable(_proxy)).version(), "2.0.3", "upgraded");
    }

    function _composeMessage(
        uint32 _srcEid,
        uint32 _dstEid,
        bytes32 _composeFrom,
        address _recipient,
        bytes memory _data,
        uint256 _amount,
        uint64 _nonce
    ) internal pure returns (bytes memory) {
        return _composeMessage(_srcEid, _dstEid, _composeFrom, _recipient, _data, _amount, _nonce, 0);
    }

    /// @dev Compose message as the source hop encodes it: (HopMessage) without value, (HopMessage, value) with.
    function _composeMessage(
        uint32 _srcEid,
        uint32 _dstEid,
        bytes32 _composeFrom,
        address _recipient,
        bytes memory _data,
        uint256 _amount,
        uint64 _nonce,
        uint128 _value
    ) internal pure returns (bytes memory) {
        HopMessage memory m = HopMessage({
            srcEid: _srcEid,
            dstEid: _dstEid,
            dstGas: 400_000,
            sender: bytes32(uint256(uint160(address(0xA11CE)))),
            recipient: bytes32(uint256(uint160(_recipient))),
            data: _data
        });
        bytes memory hopMessage = _value == 0 ? abi.encode(m) : abi.encode(m, _value);
        return OFTComposeMsgCodec.encode(_nonce, _srcEid, _amount, abi.encodePacked(_composeFrom, hopMessage));
    }

    /// @dev Last PacketSent the endpoint emitted: guid, options and the OFT compose payload (the hop message).
    function _sentPacket() internal returns (bytes32 guid, bytes memory options, bytes memory composeMsg) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == PACKET_SENT) {
                bytes memory payload;
                (payload, options, ) = abi.decode(logs[i - 1].data, (bytes, bytes, address));
                // PacketV1 header (81) | guid (32) | OFT message: sendTo (32) | amountSD (8) | composeFrom (32) | composeMsg
                guid = bytes32(_slice(payload, 81, 32));
                composeMsg = _slice(payload, 81 + 32 + 72, payload.length - (81 + 32 + 72));
                return (guid, options, composeMsg);
            }
        }
        revert("no PacketSent");
    }

    function _slice(bytes memory _b, uint256 _start, uint256 _len) internal pure returns (bytes memory out) {
        out = new bytes(_len);
        for (uint256 i; i < _len; ++i) out[i] = _b[_start + i];
    }

    /// @dev Queue a compose at the real endpoint as the OFT would after lzReceive, so tests go through
    ///      EndpointV2.lzCompose exactly as an executor (or anyone else) would.
    function _queueCompose(
        address _endpoint,
        address _oft,
        address _hop,
        bytes32 _guid,
        bytes memory _message
    ) internal {
        vm.prank(_oft);
        IMessagingComposer(_endpoint).sendCompose(_hop, _guid, 0, _message);
    }

    /// @dev Options of the last PacketSent the endpoint emitted.
    function _sentOptions() internal returns (bytes memory options) {
        Vm.Log[] memory logs = vm.getRecordedLogs();
        for (uint256 i = logs.length; i > 0; --i) {
            if (logs[i - 1].topics[0] == PACKET_SENT) {
                (, options, ) = abi.decode(logs[i - 1].data, (bytes, bytes, address));
                return options;
            }
        }
        revert("no PacketSent");
    }

    function _contains(bytes memory _haystack, bytes memory _needle) internal pure returns (bool) {
        if (_needle.length > _haystack.length) return false;
        for (uint256 i; i <= _haystack.length - _needle.length; ++i) {
            bool found = true;
            for (uint256 j; j < _needle.length; ++j) {
                if (_haystack[i + j] != _needle[j]) {
                    found = false;
                    break;
                }
            }
            if (found) return true;
        }
        return false;
    }
}

/// @dev The live Fraxtal hub, upgraded in place.
contract FraxtalHopComposeValueForkTest is ComposeValueForkBase {
    FraxtalHopV201 internal hub = FraxtalHopV201(payable(0x00000000e18aFc20Afe54d4B2C8688bB60c06B36));
    address internal constant FRXUSD_OFT = 0x96A394058E2b84A89bac9667B19661Ed003cF5D4;
    address internal constant FRXUSD = 0xFc00000000000000000000000000000000000001;

    PayableComposer internal composer;
    NonPayableComposer internal legacy;
    address internal endpoint;
    bytes32 internal ethereumHop;

    function setUp() public {
        vm.createSelectFork(vm.envString("FRAXTAL_MAINNET_URL"));
        _upgrade(address(hub), address(new FraxtalHopV201()));
        composer = new PayableComposer();
        legacy = new NonPayableComposer();
        endpoint = hub.endpoint();
        ethereumHop = hub.remoteHop(ETHEREUM_EID);
        deal(endpoint, 100 ether);
    }

    /// @dev Ethereum -> Fraxtal: the compose value the executor delivers reaches the composer, and the hub's own
    ///      balance is untouched.
    function test_lzCompose_forwardsValueToComposer() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 100e18);
        uint256 hubNative = address(hub).balance;
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(composer),
            hex"01",
            100e18,
            1,
            7 ether
        );

        vm.prank(endpoint);
        hub.lzCompose{ value: 7 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(composer.lastValue(), 7 ether, "value delivered");
        assertEq(composer.lastAmount(), 100e18, "tokens delivered");
        assertEq(composer.lastSrcEid(), ETHEREUM_EID, "trusted srcEid kept");
        assertEq(address(hub).balance, hubNative, "hub float untouched");
    }

    /// @dev Value to a composer that is not payable reverts, so the compose stays retryable at the endpoint.
    function test_lzCompose_valueToNonPayableComposer_staysRetryable() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(legacy),
            hex"01",
            1e18,
            2,
            1 ether
        );

        vm.prank(endpoint);
        vm.expectRevert();
        hub.lzCompose{ value: 1 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        bytes32 hash = keccak256(abi.encode(FRXUSD_OFT, ETHEREUM_EID, uint64(2), ethereumHop));
        assertFalse(hub.messageProcessed(hash), "not marked processed");
    }

    /// @dev Without value, existing non-payable composers are called exactly as before the upgrade.
    function test_lzCompose_noValue_nonPayableComposerUnchanged() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(legacy),
            hex"01",
            1e18,
            3
        );

        vm.prank(endpoint);
        hub.lzCompose(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(legacy.calls(), 1, "legacy composer called");
    }

    /// @dev (a) A delivery that brings less than the encoded value reverts before the composer runs.
    function test_lzCompose_valueBelowEncoded_reverts() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(composer),
            hex"01",
            1e18,
            4,
            1 ether
        );

        vm.prank(endpoint);
        vm.expectRevert(HopV201.InsufficientComposeValue.selector);
        hub.lzCompose{ value: 1 ether - 1 }(FRXUSD_OFT, bytes32(0), message, address(0), "");
        assertEq(composer.lastValue(), 0, "composer not run");
    }

    /// @dev (b) Front-run through the real endpoint: anyone executes the queued compose with no value. It reverts,
    ///      the endpoint keeps the compose queued and the hop does not mark it processed, so the executor's
    ///      delivery with the value still goes through.
    function test_lzCompose_frontRunWithoutValue_staysRetryable() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(composer),
            hex"01",
            1e18,
            5,
            2 ether
        );
        bytes32 guid = keccak256("frontrun");
        _queueCompose(endpoint, FRXUSD_OFT, address(hub), guid, message);
        IMessagingComposer ep = IMessagingComposer(endpoint);

        address attacker = makeAddr("attacker");
        vm.prank(attacker);
        vm.expectRevert(HopV201.InsufficientComposeValue.selector);
        ep.lzCompose(FRXUSD_OFT, address(hub), guid, 0, message, "");

        assertEq(ep.composeQueue(FRXUSD_OFT, address(hub), guid, 0), keccak256(message), "still queued");
        bytes32 hash = keccak256(abi.encode(FRXUSD_OFT, ETHEREUM_EID, uint64(5), ethereumHop));
        assertFalse(hub.messageProcessed(hash), "not marked processed");

        address executor = makeAddr("executor");
        deal(executor, 2 ether);
        vm.prank(executor);
        ep.lzCompose{ value: 2 ether }(FRXUSD_OFT, address(hub), guid, 0, message, "");

        assertEq(composer.lastValue(), 2 ether, "value delivered on retry");
        assertEq(composer.lastAmount(), 1e18, "tokens delivered on retry");
        assertEq(ep.composeQueue(FRXUSD_OFT, address(hub), guid, 0), bytes32(uint256(1)), "delivered");
        assertTrue(hub.messageProcessed(hash), "processed");
    }

    /// @dev (c) Exactly the encoded value reaches the composer; any excess stays on the hub.
    function test_lzCompose_excessValueStaysOnHub() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        uint256 hubNative = address(hub).balance;
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(composer),
            hex"01",
            1e18,
            6,
            1 ether
        );

        vm.prank(endpoint);
        hub.lzCompose{ value: 3 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(composer.lastValue(), 1 ether, "exactly the encoded value");
        assertEq(address(hub).balance, hubNative + 2 ether, "excess kept by the hub");
    }

    /// @dev A message without encoded value calls the composer without value, whatever msg.value the caller sends.
    function test_lzCompose_legacyMessage_ignoresMsgValue() public {
        deal(FRXUSD, address(hub), IERC20(FRXUSD).balanceOf(address(hub)) + 1e18);
        bytes memory message = _composeMessage(
            ETHEREUM_EID,
            FRAXTAL_EID,
            ethereumHop,
            address(legacy),
            hex"01",
            1e18,
            7
        );

        vm.prank(endpoint);
        hub.lzCompose{ value: 1 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(legacy.calls(), 1, "non-payable composer called");
    }

    /// @dev A local send forwards exactly the compose value and refunds the rest of msg.value.
    function test_sendLocal_forwardsComposeValue() public {
        address user = makeAddr("user");
        deal(FRXUSD, user, 10e18);
        deal(user, 2 ether);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hub), 10e18);
        assertEq(
            hub.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, _b32(address(composer)), 10e18, 0, hex"01", 1 ether),
            1 ether,
            "local quote is the value"
        );

        vm.expectRevert(HopV201.InsufficientFee.selector);
        hub.sendOFTWithComposeValue{ value: 0.5 ether }(
            FRXUSD_OFT,
            FRAXTAL_EID,
            _b32(address(composer)),
            10e18,
            0,
            hex"01",
            1 ether
        );

        hub.sendOFTWithComposeValue{ value: 1.5 ether }(
            FRXUSD_OFT,
            FRAXTAL_EID,
            _b32(address(composer)),
            10e18,
            0,
            hex"01",
            1 ether
        );
        vm.stopPrank();

        assertEq(composer.lastValue(), 1 ether, "value forwarded");
        assertEq(user.balance, 1 ether, "excess refunded");
    }

    /// @dev Fraxtal -> Base: the value is priced into the quote and written into the compose option.
    function test_toRemote_valueInQuoteAndOptions() public {
        uint128 value = 0.001 ether;
        uint128 dstGas = 500_000;
        bytes32 to = _b32(address(composer));
        uint256 plain = hub.quote(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01");
        uint256 withValue = hub.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01", value);
        assertGt(withValue, plain, "value is charged");

        address user = makeAddr("user");
        deal(FRXUSD, user, 10e18);
        deal(user, withValue);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hub), 10e18);

        vm.expectRevert(HopV201.InsufficientFee.selector);
        hub.sendOFTWithComposeValue{ value: plain }(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01", value);

        vm.recordLogs();
        hub.sendOFTWithComposeValue{ value: withValue }(FRXUSD_OFT, BASE_EID, to, 10e18, dstGas, hex"01", value);
        vm.stopPrank();

        // compose option body: index 0, gas, value; and the value is encoded in the hop message itself
        (, bytes memory options, bytes memory composeMsg) = _sentPacket();
        assertTrue(_contains(options, abi.encodePacked(uint16(0), dstGas, value)), "value in compose option");
        (HopMessage memory m, uint128 encodedValue) = abi.decode(composeMsg, (HopMessage, uint128));
        assertEq(encodedValue, value, "value in hop message");
        assertEq(m.dstEid, BASE_EID, "dstEid");
    }

    function test_valueWithoutData_reverts() public {
        vm.expectRevert(HopV201.ComposeValueUnsupported.selector);
        hub.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, _b32(address(composer)), 1e18, 0, "", 1);
    }

    function _b32(address _a) internal pure returns (bytes32) {
        return bytes32(uint256(uint160(_a)));
    }
}

/// @dev The live Ethereum remote hop, upgraded in place.
contract RemoteHopComposeValueForkTest is ComposeValueForkBase {
    RemoteHopV201 internal hop = RemoteHopV201(payable(0x0000006D38568b00B457580b734e0076C62de659));
    address internal constant FRXUSD_OFT = 0x566a6442A5A6e9895B9dCA97cC7879D632c6e4B0;
    address internal constant FRXUSD = 0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29;
    bytes32 internal constant TO = bytes32(uint256(uint160(0xC0FFEE)));
    bytes32 internal liveImplementation;

    function setUp() public {
        // CI does not define this one, so default to a public RPC
        if (!vm.envExists("ETHEREUM_MAINNET_URL")) {
            vm.setEnv("ETHEREUM_MAINNET_URL", "https://ethereum-rpc.publicnode.com");
        }
        vm.createSelectFork(vm.envString("ETHEREUM_MAINNET_URL"));
        liveImplementation = vm.load(address(hop), IMPLEMENTATION_SLOT);
        _upgrade(address(hop), address(new RemoteHopV201()));
    }

    /// @dev Ethereum -> Fraxtal: the user pays ETH for FRAX delivered with the compose, up to the executor's cap.
    function test_toFraxtal_valueInQuoteAndOptions() public {
        uint128 value = 7 ether; // 7 FRAX on Fraxtal
        uint256 plain = hop.quote(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01");
        uint256 withValue = hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", value);
        assertGt(withValue, plain, "value is charged");
        assertEq(
            hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", 0),
            plain,
            "zero value quotes as before"
        );

        address user = makeAddr("user");
        deal(FRXUSD, user, 100e18);
        deal(user, withValue);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hop), 100e18);
        vm.recordLogs();
        hop.sendOFTWithComposeValue{ value: withValue }(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", value);
        vm.stopPrank();

        // RemoteHop raises the Fraxtal compose gas to 1M; the value rides in the same option
        assertTrue(
            _contains(_sentOptions(), abi.encodePacked(uint16(0), uint128(1_000_000), value)),
            "value in compose option"
        );
    }

    /// @dev The executor refuses a native drop above its per-pathway cap; quote surfaces it before any send.
    function test_toFraxtal_aboveExecutorCap_reverts() public {
        vm.expectRevert();
        hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", 1_000 ether);
    }

    /// @dev Remote -> remote: the first leg drops no value on Fraxtal, the value rides in the hop message, and the
    ///      quote adds the hub's second-leg charge for it.
    function test_remoteToRemote_valueInMessageAndQuote() public {
        uint128 value = 0.001 ether; // ETH-denominated on Base
        uint256 plain = hop.quote(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01");
        uint256 withValue = hop.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", value);
        assertGt(withValue, plain, "second-leg value is charged");
        assertEq(hop.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", 0), plain, "zero value");

        address user = makeAddr("user");
        deal(FRXUSD, user, 1e18);
        deal(user, withValue);
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hop), 1e18);
        vm.expectRevert(HopV201.InsufficientFee.selector);
        hop.sendOFTWithComposeValue{ value: withValue - 1 }(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", value);
        vm.recordLogs();
        hop.sendOFTWithComposeValue{ value: withValue }(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", value);
        vm.stopPrank();

        (, bytes memory options, bytes memory composeMsg) = _sentPacket();
        // compose option without a value field: executor worker 1, length 19, type 3, index 0, gas
        assertTrue(
            _contains(options, abi.encodePacked(uint8(1), uint16(19), uint8(3), uint16(0), uint128(1_000_000))),
            "no value dropped on the hub"
        );
        (HopMessage memory m, uint128 encodedValue) = abi.decode(composeMsg, (HopMessage, uint128));
        assertEq(encodedValue, value, "value in hop message");
        assertEq(m.dstEid, BASE_EID, "final destination");
    }

    /// @dev Remote -> remote charges the executor's fee for the value plus 1%, rounded up. The quote is exactly what
    ///      the send takes: one wei less reverts, and anything above it is refunded.
    function testFuzz_remoteToRemote_premiumQuoteEqualsCharge(uint128 value, uint96 excess) public {
        value = uint128(bound(value, 1, 0.02 ether)); // below the Base native cap
        uint256 plain = hop.quote(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01");
        uint256 withValue = hop.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", value);
        // leg 1 and the hub's gas each price one more word of calldata when the message carries a value
        uint256 leg1Word = _leg1Fee(value) - _leg1Fee(0);
        uint256 raw = _rawValueFee(value);
        uint256 premium = (raw * 100 + 9999) / 10_000;
        assertGe(withValue - plain, raw + premium, "value and premium charged");
        assertLe(withValue - plain, raw + premium + leg1Word + _leg2WordFee(), "nothing else charged");

        // not makeAddr("user"): that key is public and its mainnet account has an EIP-7702 delegation that sweeps ETH
        address user = address(0xBEEF46);
        deal(FRXUSD, user, 2e18);
        deal(user, 2 * withValue + excess);
        uint256 hopNative = address(hop).balance;
        vm.startPrank(user);
        IERC20(FRXUSD).approve(address(hop), 2e18);
        vm.expectRevert(HopV201.InsufficientFee.selector);
        hop.sendOFTWithComposeValue{ value: withValue - 1 }(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", value);
        hop.sendOFTWithComposeValue{ value: withValue + excess }(
            FRXUSD_OFT,
            BASE_EID,
            TO,
            1e18,
            400_000,
            hex"01",
            value
        );
        vm.stopPrank();
        assertEq(user.balance, withValue + excess, "charged the quote, excess refunded");
        assertEq(address(hop).balance - hopNative, withValue - _leg1Fee(value), "hop keeps the whole second leg");
    }

    /// @dev With the source collecting 99.01% of the hub's cost before the premium, the premium closes the gap.
    function testFuzz_premiumCoversOnePercentSpread(uint128 value) public view {
        value = uint128(bound(value, 1e9, 0.02 ether));
        uint256 raw = _rawValueFee(value);
        uint256 hubCost = (raw * 10_100) / 10_000; // the hub pays 1% more than the source's own rate
        uint256 plain = hop.quote(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01");
        uint256 charged = hop.quoteWithComposeValue(FRXUSD_OFT, BASE_EID, TO, 1e18, 400_000, hex"01", value) - plain;
        assertLt(raw, hubCost, "short without the premium");
        assertGe(charged, hubCost, "covered with the premium");
    }

    /// @dev No premium when Fraxtal is the destination: the quote is the OFT's own fee, value included.
    function test_toFraxtal_noPremium() public view {
        uint128 value = 7 ether;
        uint256 quoted = hop.quoteWithComposeValue(FRXUSD_OFT, FRAXTAL_EID, TO, 100e18, 1_000_000, hex"01", value);
        HopMessage memory m = HopMessage({
            srcEid: ETHEREUM_EID,
            dstEid: FRAXTAL_EID,
            dstGas: 1_000_000,
            sender: bytes32(uint256(uint160(address(this)))),
            recipient: TO,
            data: hex"01"
        });
        SendParam memory p = SendParam({
            dstEid: FRAXTAL_EID,
            to: hop.remoteHop(FRAXTAL_EID),
            amountLD: 100e18,
            minAmountLD: 100e18,
            extraOptions: abi.encodePacked(hex"0003010023030000", uint128(1_000_000), value),
            composeMsg: abi.encode(m, value),
            oftCmd: ""
        });
        assertEq(quoted, IOFT(FRXUSD_OFT).quoteSend(p, false).nativeFee, "OFT fee only");
    }

    /// @dev Without value the quote, the hop fee and the payload are the same as on the live hop before the upgrade.
    function test_zeroValue_matchesLiveHop() public {
        address live = address(uint160(uint256(liveImplementation)));
        uint32[2] memory dst = [FRAXTAL_EID, BASE_EID];
        bytes[2] memory data = [bytes(""), bytes(hex"01")];
        address user = address(0xBEEF46);
        for (uint256 i; i < 4; ++i) {
            (uint32 d, bytes memory b) = (dst[i / 2], data[i % 2]);
            bytes32 upgraded = vm.load(address(hop), IMPLEMENTATION_SLOT);
            uint256 quoted = hop.quote(FRXUSD_OFT, d, TO, 1e18, 500_000, b);
            uint256 hopFee = hop.quoteHop(d, 500_000, b);
            bytes memory payload = _sendAndCapture(user, d, b, quoted);

            vm.store(address(hop), IMPLEMENTATION_SLOT, bytes32(uint256(uint160(live))));
            assertEq(hop.version(), "2.0.2", "live implementation");
            assertEq(hop.quote(FRXUSD_OFT, d, TO, 1e18, 500_000, b), quoted, "same quote");
            assertEq(hop.quoteHop(d, 500_000, b), hopFee, "same hop fee");
            assertEq(_sendAndCapture(user, d, b, quoted), payload, "same payload");
            vm.store(address(hop), IMPLEMENTATION_SLOT, upgraded);
        }
    }

    /// @dev Packet and options of a send that pays exactly _quoted. State is rolled back so nonces match.
    function _sendAndCapture(
        address _user,
        uint32 _dstEid,
        bytes memory _data,
        uint256 _quoted
    ) internal returns (bytes memory) {
        uint256 snap = vm.snapshotState();
        deal(FRXUSD, _user, 1e18);
        deal(_user, _quoted);
        vm.startPrank(_user);
        IERC20(FRXUSD).approve(address(hop), 1e18);
        vm.recordLogs();
        hop.sendOFT{ value: _quoted }(FRXUSD_OFT, _dstEid, TO, 1e18, 500_000, _data);
        vm.stopPrank();
        Vm.Log[] memory logs = vm.getRecordedLogs();
        bytes memory packet;
        for (uint256 i; i < logs.length; ++i) {
            if (logs[i].topics[0] == PACKET_SENT) packet = logs[i].data;
        }
        assertGt(packet.length, 0, "packet sent");
        vm.revertToState(snap);
        return packet;
    }

    /// @dev The Ethereum executor's charge for delivering _value on Base, before the premium.
    function _rawValueFee(uint128 _value) internal view returns (uint256) {
        bytes memory base = _baseOptions();
        return
            _executorFee(393, abi.encodePacked(base, hex"010023030000", uint128(400_000), _value)) -
            _executorFee(393, abi.encodePacked(base, hex"010013030000", uint128(400_000)));
    }

    /// @dev Upper bound for the extra calldata word on leg 2, with the lane's executor multiplier.
    function _leg2WordFee() internal view returns (uint256) {
        bytes memory options = abi.encodePacked(_baseOptions(), hex"010013030000", uint128(400_000));
        uint256 multiplier = hop.feeMultipliers(BASE_EID).executor;
        if (multiplier == 0) multiplier = 10_000;
        return ((_executorFee(393, options) - _executorFee(361, options)) * multiplier) / 10_000 + 1;
    }

    function _baseOptions() internal view returns (bytes memory options) {
        options = hop.executorOptions(BASE_EID);
        if (options.length == 0) options = hex"01001101000000000000000000000000000493E0";
    }

    function _executorFee(uint256 _size, bytes memory _options) internal view returns (uint256) {
        return IExecutorFee(hop.EXECUTOR()).getFee(BASE_EID, address(hop), _size, _options);
    }

    /// @dev What the OFT charges for leg 1 of the Base send above: no value dropped on the hub.
    function _leg1Fee(uint128 _value) internal view returns (uint256) {
        HopMessage memory m = HopMessage({
            srcEid: ETHEREUM_EID,
            dstEid: BASE_EID,
            dstGas: 400_000,
            sender: bytes32(uint256(uint160(address(this)))),
            recipient: TO,
            data: hex"01"
        });
        SendParam memory p = SendParam({
            dstEid: FRAXTAL_EID,
            to: hop.remoteHop(FRAXTAL_EID),
            amountLD: 1e18,
            minAmountLD: 1e18,
            extraOptions: abi.encodePacked(hex"0003010013030000", uint128(1_000_000)),
            composeMsg: _value == 0 ? abi.encode(m) : abi.encode(m, _value),
            oftCmd: ""
        });
        return IOFT(FRXUSD_OFT).quoteSend(p, false).nativeFee;
    }

    /// @dev (a) + (b) on a remote hop: a delivery with less than the encoded value reverts and stays queued.
    function test_lzCompose_frontRunWithoutValue_staysRetryable() public {
        PayableComposer composer = new PayableComposer();
        address endpoint = hop.endpoint();
        bytes32 hub = hop.remoteHop(FRAXTAL_EID);
        deal(FRXUSD, address(hop), IERC20(FRXUSD).balanceOf(address(hop)) + 5e18);
        bytes memory message = _composeMessage(
            FRAXTAL_EID,
            ETHEREUM_EID,
            hub,
            address(composer),
            hex"01",
            5e18,
            2,
            0.01 ether
        );
        bytes32 guid = keccak256("frontrun-remote");
        _queueCompose(endpoint, FRXUSD_OFT, address(hop), guid, message);
        IMessagingComposer ep = IMessagingComposer(endpoint);

        address attacker = makeAddr("attacker");
        deal(attacker, 1 ether);
        vm.startPrank(attacker);
        vm.expectRevert(HopV201.InsufficientComposeValue.selector);
        ep.lzCompose(FRXUSD_OFT, address(hop), guid, 0, message, "");
        vm.expectRevert(HopV201.InsufficientComposeValue.selector);
        ep.lzCompose{ value: 0.01 ether - 1 }(FRXUSD_OFT, address(hop), guid, 0, message, "");
        vm.stopPrank();
        assertEq(ep.composeQueue(FRXUSD_OFT, address(hop), guid, 0), keccak256(message), "still queued");

        address executor = makeAddr("executor");
        deal(executor, 0.01 ether);
        vm.prank(executor);
        ep.lzCompose{ value: 0.01 ether }(FRXUSD_OFT, address(hop), guid, 0, message, "");
        assertEq(composer.lastValue(), 0.01 ether, "value delivered on retry");
        assertEq(composer.lastAmount(), 5e18, "tokens delivered on retry");
    }

    /// @dev Fraxtal -> Ethereum: the remote hop forwards the delivered value to the composer.
    function test_lzCompose_forwardsValueToComposer() public {
        PayableComposer composer = new PayableComposer();
        address endpoint = hop.endpoint();
        deal(endpoint, 1 ether);
        deal(FRXUSD, address(hop), IERC20(FRXUSD).balanceOf(address(hop)) + 5e18);
        bytes memory message = _composeMessage(
            FRAXTAL_EID,
            ETHEREUM_EID,
            hop.remoteHop(FRAXTAL_EID),
            address(composer),
            hex"01",
            5e18,
            1,
            0.01 ether
        );

        vm.prank(endpoint);
        hop.lzCompose{ value: 0.01 ether }(FRXUSD_OFT, bytes32(0), message, address(0), "");

        assertEq(composer.lastValue(), 0.01 ether, "value delivered");
        assertEq(composer.lastAmount(), 5e18, "tokens delivered");
    }
}

/// @dev Sei -> Fraxtal hub -> Ethereum with compose value, across three forks of the live hops upgraded in place.
contract RemoteToRemoteComposeValueForkTest is ComposeValueForkBase {
    uint32 internal constant SEI_EID = 30_280;
    address internal constant HOP = 0x0000006D38568b00B457580b734e0076C62de659; // every spoke
    address internal constant HUB = 0x00000000e18aFc20Afe54d4B2C8688bB60c06B36;
    address internal constant SEI_FRXUSD_OFT = 0x80Eede496655FB9047dd39d9f418d5483ED600df; // OFT is the token
    address internal constant FRAXTAL_FRXUSD_OFT = 0x96A394058E2b84A89bac9667B19661Ed003cF5D4;
    address internal constant FRAXTAL_FRXUSD = 0xFc00000000000000000000000000000000000001;
    address internal constant ETH_FRXUSD_OFT = 0x566a6442A5A6e9895B9dCA97cC7879D632c6e4B0;
    address internal constant ETH_FRXUSD = 0xCAcd6fd266aF91b8AeD52aCCc382b4e165586E29;
    address internal constant COMPOSER = address(0xC0DE);

    uint256 internal seiFork;
    uint256 internal fraxtalFork;
    uint256 internal ethFork;

    function setUp() public {
        seiFork = vm.createFork(vm.envOr("SEI_MAINNET_URL", string("https://sei-evm-rpc.publicnode.com")));
        fraxtalFork = vm.createFork(vm.envOr("FRAXTAL_MAINNET_URL", string("https://rpc.frax.com")));
        ethFork = vm.createFork(vm.envOr("ETHEREUM_MAINNET_URL", string("https://ethereum-rpc.publicnode.com")));
        vm.selectFork(seiFork);
        _upgrade(HOP, address(new RemoteHopV201()));
        vm.selectFork(fraxtalFork);
        _upgrade(HUB, address(new FraxtalHopV201()));
        vm.selectFork(ethFork);
        _upgrade(HOP, address(new RemoteHopV201()));
        vm.etch(COMPOSER, type(PayableComposer).runtimeCode);
    }

    /// @dev The Sei executor's charge for delivering _value on Ethereum, with no hop multiplier applied.
    function _rawValueFee(
        RemoteHopV201 _hop,
        uint32 _dstEid,
        uint128 _dstGas,
        uint128 _value
    ) internal view returns (uint256) {
        bytes memory base = _hop.executorOptions(_dstEid);
        if (base.length == 0) base = hex"01001101000000000000000000000000000493E0";
        IExecutorFee ex = IExecutorFee(_hop.EXECUTOR());
        uint256 withValue = ex.getFee(
            _dstEid,
            address(_hop),
            393,
            abi.encodePacked(base, hex"010023030000", _dstGas, _value)
        );
        uint256 without = ex.getFee(_dstEid, address(_hop), 393, abi.encodePacked(base, hex"010013030000", _dstGas));
        return withValue - without;
    }

    function test_seiToEthereum_composeValueThroughHub() public {
        uint128 value = 0.002 ether; // ETH on Ethereum
        uint128 dstGas = 400_000;
        uint256 amount = 10e18;
        bytes32 to = bytes32(uint256(uint160(COMPOSER)));

        // Leg 1, on Sei: the user pays the first leg plus the hub's second leg, value included, up front.
        vm.selectFork(seiFork);
        RemoteHopV201 seiHop = RemoteHopV201(payable(HOP));
        uint256 plain = seiHop.quote(SEI_FRXUSD_OFT, ETHEREUM_EID, to, amount, dstGas, hex"01");
        uint256 total = seiHop.quoteWithComposeValue(SEI_FRXUSD_OFT, ETHEREUM_EID, to, amount, dstGas, hex"01", value);
        assertGt(total, plain, "value is charged at the source");
        // The value is charged at the executor's own rate, not discounted by the lane's executor multiplier (which
        // calibrates gas only and is below 1x on Sei -> Ethereum): the hub pays the full value on the second leg.
        uint256 rawValue = _rawValueFee(seiHop, ETHEREUM_EID, dstGas, value);
        assertGe(total - plain, (rawValue * 10_100) / 10_000, "value and premium not discounted");

        address user = makeAddr("user");
        deal(SEI_FRXUSD_OFT, user, amount);
        deal(user, total);
        uint256 hopNative = HOP.balance;
        vm.startPrank(user);
        IERC20(SEI_FRXUSD_OFT).approve(HOP, amount);
        vm.expectRevert(HopV201.InsufficientFee.selector);
        seiHop.sendOFTWithComposeValue{ value: total - 1 }(
            SEI_FRXUSD_OFT,
            ETHEREUM_EID,
            to,
            amount,
            dstGas,
            hex"01",
            value
        );
        vm.recordLogs();
        seiHop.sendOFTWithComposeValue{ value: total }(
            SEI_FRXUSD_OFT,
            ETHEREUM_EID,
            to,
            amount,
            dstGas,
            hex"01",
            value
        );
        vm.stopPrank();
        assertEq(user.balance, 0, "user paid the full quote");
        uint256 hopFeeKept = HOP.balance - hopNative;
        // what the spoke keeps is the hub's second-leg charge; with value it exceeds the plain hop fee
        assertGt(
            HOP.balance - hopNative,
            seiHop.quoteHop(ETHEREUM_EID, dstGas, hex"01"),
            "second leg priced with value"
        );

        (, bytes memory options1, bytes memory composeMsg1) = _sentPacket();
        // compose option without a value field: executor worker 1, length 19, type 3, index 0, gas
        assertTrue(
            _contains(options1, abi.encodePacked(uint8(1), uint16(19), uint8(3), uint16(0), uint128(1_000_000))),
            "no value dropped on the hub"
        );
        (HopMessage memory m1, uint128 v1) = abi.decode(composeMsg1, (HopMessage, uint128));
        assertEq(v1, value, "leg 1 carries the value in the hop message");
        assertEq(m1.srcEid, SEI_EID, "srcEid");
        assertEq(m1.dstEid, ETHEREUM_EID, "dstEid");

        // Leg 2, on Fraxtal: the hub forwards to Ethereum and pays the second leg, value included, from its balance.
        vm.selectFork(fraxtalFork);
        FraxtalHopV201 hub = FraxtalHopV201(payable(HUB));
        deal(FRAXTAL_FRXUSD, HUB, IERC20(FRAXTAL_FRXUSD).balanceOf(HUB) + amount);
        address fraxtalEndpoint = hub.endpoint();
        bytes memory message1 = OFTComposeMsgCodec.encode(
            1,
            SEI_EID,
            amount,
            abi.encodePacked(hub.remoteHop(SEI_EID), composeMsg1)
        );
        uint256 hubNative = HUB.balance;
        vm.recordLogs();
        vm.prank(fraxtalEndpoint);
        hub.lzCompose(FRAXTAL_FRXUSD_OFT, bytes32(0), message1, address(0), "");
        assertLt(HUB.balance, hubNative, "hub paid the second leg");
        emit log_named_uint("hub second-leg cost (FRAX wei)", hubNative - HUB.balance);
        emit log_named_uint("second-leg fee kept by the Sei hop (SEI wei)", hopFeeKept);
        emit log_named_uint("of which value and premium (SEI wei)", rawValue + (rawValue * 100 + 9999) / 10_000);

        (bytes32 guid2, bytes memory options2, bytes memory composeMsg2) = _sentPacket();
        assertTrue(_contains(options2, abi.encodePacked(uint16(0), dstGas, value)), "value dropped on Ethereum");
        (HopMessage memory m2, uint128 v2) = abi.decode(composeMsg2, (HopMessage, uint128));
        assertEq(v2, value, "leg 2 carries the value in the hop message");
        assertEq(m2.srcEid, SEI_EID, "original srcEid kept");
        assertEq(m2.recipient, to, "recipient kept");

        // Final delivery, on Ethereum, through the real endpoint: a front-run without value reverts and stays
        // queued; the executor's delivery with the value reaches the composer.
        vm.selectFork(ethFork);
        RemoteHopV201 ethHop = RemoteHopV201(payable(HOP));
        address ethEndpoint = ethHop.endpoint();
        deal(ETH_FRXUSD, HOP, IERC20(ETH_FRXUSD).balanceOf(HOP) + amount);
        bytes memory message2 = OFTComposeMsgCodec.encode(
            1,
            FRAXTAL_EID,
            amount,
            abi.encodePacked(ethHop.remoteHop(FRAXTAL_EID), composeMsg2)
        );
        _queueCompose(ethEndpoint, ETH_FRXUSD_OFT, HOP, guid2, message2);
        IMessagingComposer ep = IMessagingComposer(ethEndpoint);

        vm.prank(makeAddr("attacker"));
        vm.expectRevert(HopV201.InsufficientComposeValue.selector);
        ep.lzCompose(ETH_FRXUSD_OFT, HOP, guid2, 0, message2, "");
        assertEq(ep.composeQueue(ETH_FRXUSD_OFT, HOP, guid2, 0), keccak256(message2), "still queued");

        address executor = makeAddr("executor");
        deal(executor, value);
        vm.prank(executor);
        ep.lzCompose{ value: value }(ETH_FRXUSD_OFT, HOP, guid2, 0, message2, "");

        PayableComposer composer = PayableComposer(COMPOSER);
        assertEq(composer.lastValue(), value, "value reached the Ethereum composer");
        assertEq(composer.lastAmount(), amount, "tokens reached the Ethereum composer");
        assertEq(composer.lastSrcEid(), SEI_EID, "composer sees Sei as the source");
    }
}
