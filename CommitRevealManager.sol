// SPDX-License-Identifier: MIT
pragma solidity >=0.8.29;

import { IOrdersManager } from "../../interfaces/IOrdersManager.sol";
import { PlaceOrderParams } from "../../types/OrderTypes.sol";

/// @title CommitRevealManager
/// @notice Implements a commit-reveal scheme for hidden orders on RISEx.
/// @dev Users commit a hash of their order params + salt, wait a minimum number of blocks,
///      then reveal the original params to atomically place the order on the OrdersManager.
///      This prevents front-running by hiding order details until the reveal window.
///
///      Integration: On reveal, this contract forwards the placeOrder call to OrdersManager
///      using the ERC-2771 trusted forwarder pattern (appending the trader address to calldata).
///      OrdersManager must be configured to trust this contract as its trusted forwarder.
contract CommitRevealManager {
    struct OrderCommitment {
        bytes32 hash; // keccak256(abi.encode(orderParams, salt))
        uint64 commitBlock; // block when committed
        uint64 revealStart; // earliest block to reveal (commitBlock + MIN_REVEAL_DELAY)
        uint64 expiry; // latest block to reveal
        bool revealed; // prevent double-reveal
        address trader; // who committed (order will be placed for this address)
    }

    IOrdersManager public immutable ordersManager;

    uint64 public constant MIN_REVEAL_DELAY = 1; // blocks
    uint64 public constant REVEAL_WINDOW = 10; // blocks to reveal before expiry

    mapping(bytes32 commitmentId => OrderCommitment) public commitments;

    event OrderCommitted(
        address indexed trader, bytes32 indexed commitmentId, uint64 revealStart, uint64 expiry
    );

    event OrderRevealed(address indexed trader, bytes32 indexed commitmentId, uint80 orderId);

    event CommitmentCancelled(address indexed trader, bytes32 indexed commitmentId);

    error TooEarly(uint64 currentBlock, uint64 revealStart);
    error CommitmentExpired(uint64 currentBlock, uint64 expiry);
    error AlreadyRevealed();
    error HashMismatch(bytes32 expected, bytes32 actual);
    error CommitmentNotFound();
    error NotTrader();
    error InvalidCommitmentHash();

    constructor(address _ordersManager) {
        ordersManager = IOrdersManager(_ordersManager);
    }

    /// @notice Commits a hash of order parameters. The actual order details remain hidden.
    /// @param commitmentHash keccak256(abi.encode(PlaceOrderParams, salt))
    /// @return commitmentId Unique identifier for this commitment
    function commitOrder(
        bytes32 commitmentHash
    ) external returns (bytes32 commitmentId) {
        if (commitmentHash == bytes32(0)) revert InvalidCommitmentHash();

        address trader = msg.sender;
        commitmentId = keccak256(abi.encodePacked(trader, commitmentHash, block.number));

        uint64 revealStart = uint64(block.number) + MIN_REVEAL_DELAY;
        uint64 expiry = revealStart + REVEAL_WINDOW;

        commitments[commitmentId] = OrderCommitment({
            hash: commitmentHash,
            commitBlock: uint64(block.number),
            revealStart: revealStart,
            expiry: expiry,
            revealed: false,
            trader: trader
        });

        emit OrderCommitted(trader, commitmentId, revealStart, expiry);
    }

    /// @notice Reveals a previously committed order and atomically places it on the OrdersManager.
    /// @dev Anyone can call this (typically the backend revealer service).
    ///      The order is placed as the original trader via ERC-2771 forwarding.
    /// @param commitmentId The commitment to reveal
    /// @param params The original order parameters that were hashed
    /// @param salt The salt used in the commitment hash
    /// @return orderId The ID of the placed order
    function revealOrder(
        bytes32 commitmentId,
        PlaceOrderParams calldata params,
        bytes32 salt
    ) external returns (uint80 orderId) {
        OrderCommitment storage commitment = commitments[commitmentId];

        if (commitment.hash == bytes32(0)) revert CommitmentNotFound();
        if (commitment.revealed) revert AlreadyRevealed();
        if (uint64(block.number) < commitment.revealStart) {
            revert TooEarly(uint64(block.number), commitment.revealStart);
        }
        if (uint64(block.number) > commitment.expiry) {
            revert CommitmentExpired(uint64(block.number), commitment.expiry);
        }

        // Verify hash matches
        bytes32 computedHash = keccak256(abi.encode(params, salt));
        if (computedHash != commitment.hash) revert HashMismatch(commitment.hash, computedHash);

        commitment.revealed = true;

        // Forward placeOrder to OrdersManager using ERC-2771 pattern:
        // Append the trader address to calldata so _msgSender() returns the trader.
        bytes memory callData = abi.encodeCall(IOrdersManager.placeOrder, (params));
        bytes memory forwardedCallData = abi.encodePacked(callData, commitment.trader);

        (bool success, bytes memory returnData) = address(ordersManager).call(forwardedCallData);
        if (!success) {
            // Bubble up the revert reason from OrdersManager
            assembly {
                revert(add(returnData, 32), mload(returnData))
            }
        }

        orderId = abi.decode(returnData, (uint80));

        emit OrderRevealed(commitment.trader, commitmentId, orderId);
    }

    /// @notice Cancels a pending commitment. Only the original trader can cancel.
    /// @param commitmentId The commitment to cancel
    function cancelCommitment(
        bytes32 commitmentId
    ) external {
        OrderCommitment storage commitment = commitments[commitmentId];

        if (commitment.hash == bytes32(0)) revert CommitmentNotFound();
        if (commitment.revealed) revert AlreadyRevealed();
        if (msg.sender != commitment.trader) revert NotTrader();

        delete commitments[commitmentId];

        emit CommitmentCancelled(msg.sender, commitmentId);
    }

    /// @notice Returns the full commitment data for a given commitment ID.
    /// @param commitmentId The commitment to query
    /// @return The OrderCommitment struct
    function getCommitment(
        bytes32 commitmentId
    ) external view returns (OrderCommitment memory) {
        return commitments[commitmentId];
    }
}
