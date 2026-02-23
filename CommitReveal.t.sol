// SPDX-License-Identifier: UNLICENSED
pragma solidity >=0.8.29 <0.9.0;

import { ITransparentUpgradeableProxy } from "@openzeppelin/contracts/proxy/transparent/TransparentUpgradeableProxy.sol";

import { IOrdersManager } from "src/interfaces/IOrdersManager.sol";
import { OrdersManager } from "src/protocols/perps/OrdersManager.sol";
import { CommitRevealManager } from "src/protocols/perps/CommitRevealManager.sol";
import {
    Order,
    OrderSide,
    OrderType,
    PlaceOrderParams,
    STPMode,
    TimeInForce
} from "src/types/OrderTypes.sol";
import { BaseSetup, PlaceOrderParamsExpanded } from "tests/base/Setup.t.sol";

contract CommitRevealTest is BaseSetup {
    CommitRevealManager internal crm;
    uint256 internal btcMarketId;

    address internal trader = makeAddr("trader");
    address internal revealer = makeAddr("revealer"); // simulates backend

    function setUp() public override {
        super.setUp();

        // Deploy CommitRevealManager pointing at the OrdersManager proxy
        crm = new CommitRevealManager(address(deployment.ordersManagerProxy));

        // Upgrade OrdersManager implementation to trust CommitRevealManager as ERC-2771 forwarder.
        // This replaces the router as the trusted forwarder for this test suite.
        OrdersManager newImpl = new OrdersManager(address(crm));
        _getProxyAdminAddress(address(deployment.ordersManagerProxy)).upgradeAndCall(
            ITransparentUpgradeableProxy(payable(address(deployment.ordersManagerProxy))), address(newImpl), ""
        );

        // Setup market and fund accounts
        btcMarketId = _setupBtcMarket();
        _deposit(trader, INITIAL_USDC_DEPOSIT);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Helpers
    // ═══════════════════════════════════════════════════════════════════

    function _defaultOrderParams() internal view returns (PlaceOrderParams memory) {
        return _toCompactParams(
            PlaceOrderParamsExpanded({
                marketId: btcMarketId,
                size: 1e18, // 1 BTC
                price: 100_000e18, // $100,000
                side: OrderSide.Buy,
                stpMode: STPMode.ExpireMaker,
                orderType: OrderType.Limit,
                postOnly: false,
                reduceOnly: false,
                timeInForce: TimeInForce.GoodTillCancelled,
                expiry: 0
            })
        );
    }

    function _computeCommitmentHash(
        PlaceOrderParams memory params,
        bytes32 salt
    ) internal pure returns (bytes32) {
        return keccak256(abi.encode(params, salt));
    }

    function _commitAs(
        address account,
        bytes32 commitmentHash
    ) internal returns (bytes32 commitmentId) {
        vm.prank(account);
        commitmentId = crm.commitOrder(commitmentHash);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Happy Path
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Full commit-reveal flow: commit, wait, reveal, verify order placed for trader
    function test_commitAndRevealPlacesLimitOrder() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("secret_salt_1");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        // 1. Trader commits
        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Verify commitment stored correctly
        CommitRevealManager.OrderCommitment memory c = crm.getCommitment(commitmentId);
        assertEq(c.hash, commitmentHash, "hash mismatch");
        assertEq(c.trader, trader, "trader mismatch");
        assertEq(c.commitBlock, uint64(block.number), "commitBlock mismatch");
        assertEq(c.revealStart, uint64(block.number) + 1, "revealStart mismatch");
        assertEq(c.expiry, uint64(block.number) + 11, "expiry mismatch");
        assertFalse(c.revealed, "should not be revealed yet");

        // 2. Wait past MIN_REVEAL_DELAY
        vm.roll(block.number + 3);

        // 3. Revealer (backend) reveals
        vm.prank(revealer);
        uint80 orderId = crm.revealOrder(commitmentId, params, salt);

        // 4. Verify order placed for the trader on OrdersManager
        Order memory order = deployment.ordersManagerProxy.getOrder(btcMarketId, orderId);
        assertEq(order.user, trader, "order should belong to trader");
        assertEq(order.size, 1e18, "order size mismatch");
        assertEq(uint8(order.side), uint8(OrderSide.Buy), "order side mismatch");

        // 5. Verify commitment marked as revealed
        c = crm.getCommitment(commitmentId);
        assertTrue(c.revealed, "should be revealed");
    }

    /// @notice Reveal at the exact revealStart block (boundary test)
    function test_revealAtExactRevealStart() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("salt_boundary");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        uint256 commitBlock = block.number;
        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Roll to exactly revealStart (commitBlock + 1)
        vm.roll(commitBlock + 1);

        vm.prank(revealer);
        uint80 orderId = crm.revealOrder(commitmentId, params, salt);

        Order memory order = deployment.ordersManagerProxy.getOrder(btcMarketId, orderId);
        assertEq(order.user, trader);
    }

    /// @notice Reveal at the exact expiry block (boundary test)
    function test_revealAtExactExpiry() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("salt_expiry_boundary");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        uint256 commitBlock = block.number;
        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Roll to exactly expiry (commitBlock + 1 + 10 = commitBlock + 11)
        vm.roll(commitBlock + 11);

        vm.prank(revealer);
        uint80 orderId = crm.revealOrder(commitmentId, params, salt);

        Order memory order = deployment.ordersManagerProxy.getOrder(btcMarketId, orderId);
        assertEq(order.user, trader);
    }

    /// @notice Commit and reveal results in an order that matches against existing liquidity
    function test_commitRevealMatchesAgainstExistingOrder() external {
        address counterparty = makeAddr("counterparty");
        _deposit(counterparty, INITIAL_USDC_DEPOSIT);

        // Counterparty places a sell limit order at $100,000
        _placeLimitOrder(btcMarketId, counterparty, 0.5e18, 100_000e18, OrderSide.Sell, false, false);

        // Trader commits a market buy order
        PlaceOrderParams memory params = _toCompactParams(
            PlaceOrderParamsExpanded({
                marketId: btcMarketId,
                size: 0.5e18,
                price: 100_000e18,
                side: OrderSide.Buy,
                stpMode: STPMode.ExpireMaker,
                orderType: OrderType.Market,
                postOnly: false,
                reduceOnly: false,
                timeInForce: TimeInForce.FillOrKill,
                expiry: 0
            })
        );
        bytes32 salt = keccak256("match_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Wait and reveal
        vm.roll(block.number + 3);

        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);

        // Verify trader now has a position (order was matched)
        assertGt(deployment.ordersManagerProxy.getPosition(btcMarketId, trader).size, 0, "trader should have position");
    }

    /// @notice The trader themselves can also be the revealer
    function test_traderRevealsOwnCommitment() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("self_reveal");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        vm.roll(block.number + 3);

        // Trader reveals their own commitment
        vm.prank(trader);
        uint80 orderId = crm.revealOrder(commitmentId, params, salt);

        Order memory order = deployment.ordersManagerProxy.getOrder(btcMarketId, orderId);
        assertEq(order.user, trader);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Timing Constraints
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Reveal before MIN_REVEAL_DELAY should revert
    function test_revertRevealTooEarly() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("early_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Read the stored revealStart from the commitment
        CommitRevealManager.OrderCommitment memory c = crm.getCommitment(commitmentId);
        uint64 revealStart = c.revealStart;

        // Stay at commit block (need at least 1 block advance)
        uint64 currentBlock = uint64(block.number);

        vm.expectRevert(abi.encodeWithSelector(CommitRevealManager.TooEarly.selector, currentBlock, revealStart));
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);
    }

    /// @notice Reveal at the same block as commit should revert
    function test_revertRevealSameBlock() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("same_block_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // No block advancement
        vm.expectRevert();
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);
    }

    /// @notice Reveal after expiry should revert
    function test_revertRevealExpired() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("expired_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Read the stored expiry from the commitment
        CommitRevealManager.OrderCommitment memory c = crm.getCommitment(commitmentId);
        uint64 expiry = c.expiry;

        // Roll past expiry
        vm.roll(uint256(expiry) + 1);
        uint64 currentBlock = uint64(block.number);

        vm.expectRevert(
            abi.encodeWithSelector(CommitRevealManager.CommitmentExpired.selector, currentBlock, expiry)
        );
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Hash Verification
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Reveal with wrong salt should revert
    function test_revertRevealWrongSalt() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 correctSalt = keccak256("correct_salt");
        bytes32 wrongSalt = keccak256("wrong_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, correctSalt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);
        vm.roll(block.number + 3);

        vm.expectRevert(abi.encodeWithSelector(CommitRevealManager.HashMismatch.selector, commitmentHash, _computeCommitmentHash(params, wrongSalt)));
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, wrongSalt);
    }

    /// @notice Reveal with different order params should revert
    function test_revertRevealWrongParams() external {
        PlaceOrderParams memory originalParams = _defaultOrderParams();
        bytes32 salt = keccak256("params_salt");
        bytes32 commitmentHash = _computeCommitmentHash(originalParams, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);
        vm.roll(block.number + 3);

        // Try to reveal with different params (different size)
        PlaceOrderParams memory tamperedParams = _toCompactParams(
            PlaceOrderParamsExpanded({
                marketId: btcMarketId,
                size: 2e18, // different size
                price: 100_000e18,
                side: OrderSide.Buy,
                stpMode: STPMode.ExpireMaker,
                orderType: OrderType.Limit,
                postOnly: false,
                reduceOnly: false,
                timeInForce: TimeInForce.GoodTillCancelled,
                expiry: 0
            })
        );

        vm.expectRevert(); // HashMismatch
        vm.prank(revealer);
        crm.revealOrder(commitmentId, tamperedParams, salt);
    }

    /// @notice Committing with zero hash should revert
    function test_revertCommitZeroHash() external {
        vm.expectRevert(CommitRevealManager.InvalidCommitmentHash.selector);
        vm.prank(trader);
        crm.commitOrder(bytes32(0));
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Double-Reveal Prevention
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Attempting to reveal the same commitment twice should revert
    function test_revertDoubleReveal() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("double_reveal_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);
        vm.roll(block.number + 3);

        // First reveal succeeds
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);

        // Second reveal should revert
        vm.expectRevert(CommitRevealManager.AlreadyRevealed.selector);
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Cancellation
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Trader can cancel their own commitment
    function test_cancelCommitment() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("cancel_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        // Verify it exists
        assertEq(crm.getCommitment(commitmentId).hash, commitmentHash);

        // Cancel
        vm.prank(trader);
        crm.cancelCommitment(commitmentId);

        // Verify deleted
        assertEq(crm.getCommitment(commitmentId).hash, bytes32(0));
    }

    /// @notice Cancel emits the correct event
    function test_cancelCommitmentEmitsEvent() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("cancel_event_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        vm.expectEmit();
        emit CommitRevealManager.CommitmentCancelled(trader, commitmentId);

        vm.prank(trader);
        crm.cancelCommitment(commitmentId);
    }

    /// @notice Cannot cancel a commitment that was already revealed
    function test_revertCancelAlreadyRevealed() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("cancel_revealed_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);
        vm.roll(block.number + 3);

        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);

        vm.expectRevert(CommitRevealManager.AlreadyRevealed.selector);
        vm.prank(trader);
        crm.cancelCommitment(commitmentId);
    }

    /// @notice Non-trader cannot cancel someone else's commitment
    function test_revertCancelNotTrader() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("not_trader_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        vm.expectRevert(CommitRevealManager.NotTrader.selector);
        vm.prank(revealer);
        crm.cancelCommitment(commitmentId);
    }

    /// @notice Cannot cancel a non-existent commitment
    function test_revertCancelNonExistent() external {
        vm.expectRevert(CommitRevealManager.CommitmentNotFound.selector);
        vm.prank(trader);
        crm.cancelCommitment(keccak256("does_not_exist"));
    }

    /// @notice After cancellation, reveal should revert (commitment no longer exists)
    function test_revertRevealAfterCancel() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("cancel_then_reveal_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);

        vm.prank(trader);
        crm.cancelCommitment(commitmentId);

        vm.roll(block.number + 3);

        vm.expectRevert(CommitRevealManager.CommitmentNotFound.selector);
        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Multiple Commitments
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Same trader can have multiple concurrent commitments
    function test_multipleConcurrentCommitments() external {
        bytes32 salt1 = keccak256("salt_1");
        bytes32 salt2 = keccak256("salt_2");

        PlaceOrderParams memory params1 = _toCompactParams(
            PlaceOrderParamsExpanded({
                marketId: btcMarketId,
                size: 1e18,
                price: 100_000e18,
                side: OrderSide.Buy,
                stpMode: STPMode.ExpireMaker,
                orderType: OrderType.Limit,
                postOnly: false,
                reduceOnly: false,
                timeInForce: TimeInForce.GoodTillCancelled,
                expiry: 0
            })
        );

        PlaceOrderParams memory params2 = _toCompactParams(
            PlaceOrderParamsExpanded({
                marketId: btcMarketId,
                size: 0.5e18,
                price: 99_000e18,
                side: OrderSide.Buy,
                stpMode: STPMode.ExpireMaker,
                orderType: OrderType.Limit,
                postOnly: false,
                reduceOnly: false,
                timeInForce: TimeInForce.GoodTillCancelled,
                expiry: 0
            })
        );

        bytes32 hash1 = _computeCommitmentHash(params1, salt1);
        bytes32 hash2 = _computeCommitmentHash(params2, salt2);

        bytes32 cid1 = _commitAs(trader, hash1);
        bytes32 cid2 = _commitAs(trader, hash2);

        // Both should exist and be independent
        assertTrue(cid1 != cid2, "commitment IDs should differ");
        assertEq(crm.getCommitment(cid1).hash, hash1);
        assertEq(crm.getCommitment(cid2).hash, hash2);

        vm.roll(block.number + 3);

        // Reveal both
        vm.prank(revealer);
        uint80 oid1 = crm.revealOrder(cid1, params1, salt1);

        vm.prank(revealer);
        uint80 oid2 = crm.revealOrder(cid2, params2, salt2);

        // Verify both orders placed for trader
        assertEq(deployment.ordersManagerProxy.getOrder(btcMarketId, oid1).user, trader);
        assertEq(deployment.ordersManagerProxy.getOrder(btcMarketId, oid2).user, trader);
        assertEq(deployment.ordersManagerProxy.getOrder(btcMarketId, oid1).size, 1e18);
        assertEq(deployment.ordersManagerProxy.getOrder(btcMarketId, oid2).size, 0.5e18);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Events
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Commit emits the correct event
    function test_commitEmitsEvent() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("event_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        uint64 expectedRevealStart = uint64(block.number) + 1;
        uint64 expectedExpiry = expectedRevealStart + 10;

        // We know the commitmentId deterministically
        bytes32 expectedId = keccak256(abi.encodePacked(trader, commitmentHash, block.number));

        vm.expectEmit();
        emit CommitRevealManager.OrderCommitted(trader, expectedId, expectedRevealStart, expectedExpiry);

        vm.prank(trader);
        crm.commitOrder(commitmentHash);
    }

    /// @notice Reveal emits the correct event
    function test_revealEmitsEvent() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("reveal_event_salt");
        bytes32 commitmentHash = _computeCommitmentHash(params, salt);

        bytes32 commitmentId = _commitAs(trader, commitmentHash);
        vm.roll(block.number + 3);

        // We expect the OrderRevealed event (orderId = 1 since it's the first order)
        vm.expectEmit(true, true, false, false);
        emit CommitRevealManager.OrderRevealed(trader, commitmentId, 0);

        vm.prank(revealer);
        crm.revealOrder(commitmentId, params, salt);
    }

    // ═══════════════════════════════════════════════════════════════════
    //  Reveal for non-existent commitment
    // ═══════════════════════════════════════════════════════════════════

    /// @notice Reveal a commitment ID that was never created
    function test_revertRevealNonExistent() external {
        PlaceOrderParams memory params = _defaultOrderParams();
        bytes32 salt = keccak256("nonexistent");

        vm.roll(block.number + 3);

        vm.expectRevert(CommitRevealManager.CommitmentNotFound.selector);
        vm.prank(revealer);
        crm.revealOrder(keccak256("bogus_id"), params, salt);
    }
}
