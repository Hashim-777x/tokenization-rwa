// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol";
import {FunctionsClient} from "@chainlink/contracts/src/v0.8/functions/dev/v1_0_0/FunctionsClient.sol";
import {FunctionsRequest} from "@chainlink/contracts/src/v0.8/functions/dev/v1_0_0/libraries/FunctionsRequest.sol";
import {dTSLA} from "../src/dTSLA.sol";
import {MockRouter} from "./mocks/MockRouter.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

contract dTSLATest is Test {
    using FunctionsRequest for FunctionsRequest.Request;

    // dTSLA hardcodes these Sepolia addresses, so the mocks are placed at them.
    address private constant ROUTER = 0xb83E47C2bC239B3bf370bc41e1459A34b41238D0;
    MockPriceFeed private constant TSLA_FEED = MockPriceFeed(0xc59E3633BAAC79493d908e63626716e204A45EdF);
    MockPriceFeed private constant USDC_FEED = MockPriceFeed(0xA2F78ab2355fe2f984D808B5CeE7FD0A93D5270E);
    MockUSDC private constant USDC = MockUSDC(0xbAEA218C8EE122960D54c63CF03C098723e82fB0);

    dTSLA private token;
    address private alice = makeAddr("alice");
    address private bob = makeAddr("bob");

    function setUp() public {
        vm.warp(1_800_000_000);
        vm.etch(ROUTER, type(MockRouter).runtimeCode);
        vm.etch(address(TSLA_FEED), type(MockPriceFeed).runtimeCode);
        vm.etch(address(USDC_FEED), type(MockPriceFeed).runtimeCode);
        vm.etch(address(USDC), address(new MockUSDC()).code);
        TSLA_FEED.set(100e8, block.timestamp); // $100
        USDC_FEED.set(1e8, block.timestamp); // $1

        // The test contract deploys the token, so it is the owner.
        token = new dTSLA("mint source", 1, "redeem source");
        token.setDonHostedSecretsVersion(123);
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _fulfill(bytes32 requestId, uint256 value) private {
        vm.prank(ROUTER);
        token.handleOracleFulfillment(requestId, abi.encode(value), "");
    }

    function _fulfillWithError(bytes32 requestId) private {
        vm.prank(ROUTER);
        token.handleOracleFulfillment(requestId, "", "API down");
    }

    /// @dev Mints to the owner with ample collateral, then hands the tokens to `to`.
    function _giveTokens(address to, uint256 amount) private {
        bytes32 requestId = token.sendMintRequest(amount);
        _fulfill(requestId, type(uint128).max);
        assertTrue(token.transfer(to, amount));
    }

    /*//////////////////////////////////////////////////////////////
                                MINTING
    //////////////////////////////////////////////////////////////*/

    function test_mint_succeedsAtExactly200PercentCollateral() public {
        bytes32 requestId = token.sendMintRequest(1e18);
        _fulfill(requestId, 200e18);
        assertEq(token.balanceOf(address(this)), 1e18);
        assertEq(token.totalSupply(), 1e18);
    }

    function test_mint_revertsJustBelow200PercentCollateral() public {
        bytes32 requestId = token.sendMintRequest(1e18);
        vm.expectRevert(dTSLA.dTSLA__NotEnoughCollateral.selector);
        _fulfill(requestId, 200e18 - 1);
    }

    /// @dev The first mint is the most expensive callback, because every storage slot starts empty.
    function test_mint_callbackFitsInGasLimit() public {
        bytes32 requestId = token.sendMintRequest(1e18);
        uint32 gasLimit = MockRouter(ROUTER).MAX_CALLBACK_GAS();

        // A real callback is its own transaction, so it starts with cold storage
        vm.cool(address(token));
        vm.cool(address(TSLA_FEED));
        vm.prank(ROUTER);
        token.handleOracleFulfillment{gas: gasLimit}(requestId, abi.encode(1000e18), "");

        assertEq(token.balanceOf(address(this)), 1e18);
    }

    function test_mint_revertsWhenSecretsVersionNotSet() public {
        dTSLA fresh = new dTSLA("mint source", 1, "redeem source");
        vm.expectRevert(dTSLA.dTSLA__SecretsVersionNotSet.selector);
        fresh.sendMintRequest(1e18);
    }

    function test_mint_sendsLatestSecretsVersion() public {
        token.setDonHostedSecretsVersion(456);
        token.sendMintRequest(1e18);

        FunctionsRequest.Request memory expected;
        expected.initializeRequestForInlineJavaScript("mint source");
        expected.addDONHostedSecrets(0, 456);
        assertEq(MockRouter(ROUTER).lastData(), expected.encodeCBOR());
    }

    function test_setSecretsVersion_revertsWhenCallerIsNotOwner() public {
        vm.prank(alice);
        vm.expectRevert("Only callable by owner");
        token.setDonHostedSecretsVersion(456);
    }

    function test_mint_revertsWhenCallerIsNotOwner() public {
        vm.prank(alice);
        vm.expectRevert("Only callable by owner");
        token.sendMintRequest(1e18);
    }

    function test_mint_requestCannotBeMintedAgainByOwner() public {
        bytes32 requestId = token.sendMintRequest(1e18);
        _fulfill(requestId, 1000e18);

        // finishMint() used to mint the same request again on every call.
        (bool success,) = address(token).call(abi.encodeWithSignature("finishMint()"));

        assertFalse(success);
        assertEq(token.totalSupply(), 1e18);
    }

    function test_fulfill_revertsWhenCallerIsNotRouter() public {
        bytes32 requestId = token.sendMintRequest(1e18);
        vm.expectRevert(FunctionsClient.OnlyRouterCanFulfill.selector);
        token.handleOracleFulfillment(requestId, abi.encode(1000e18), "");
    }

    /*//////////////////////////////////////////////////////////////
                        EVENTS AND ORACLE ERRORS
    //////////////////////////////////////////////////////////////*/

    function test_oracleError_mintKeepsLastBalanceAndEmitsReason() public {
        _fulfill(token.sendMintRequest(1e18), 1000e18);
        bytes32 requestId = token.sendMintRequest(1e18);

        vm.expectEmit(address(token));
        emit dTSLA.RequestFailed(requestId, "API down");
        _fulfillWithError(requestId);

        assertEq(token.totalSupply(), 1e18);
        assertEq(token.getPortfolioBalance(), 1000e18);
    }

    function test_oracleError_redeemReturnsTokensAndEmitsReason() public {
        _giveTokens(alice, 2e18);
        vm.prank(alice);
        token.sendRedeemRequest(2e18);

        vm.expectEmit(address(token));
        emit dTSLA.RequestFailed(bytes32(uint256(2)), "API down");
        _fulfillWithError(bytes32(uint256(2)));

        assertEq(token.balanceOf(alice), 2e18);
    }

    function test_events_mint() public {
        bytes32 requestId = bytes32(uint256(1));
        vm.expectEmit(address(token));
        emit dTSLA.MintRequested(requestId, address(this), 1e18);
        token.sendMintRequest(1e18);

        vm.expectEmit(address(token));
        emit dTSLA.MintFulfilled(requestId, address(this), 1e18);
        _fulfill(requestId, 1000e18);
    }

    function test_events_redeemAndWithdraw() public {
        _giveTokens(alice, 2e18);
        USDC.mint(address(token), 200e6);
        bytes32 requestId = bytes32(uint256(2));

        vm.expectEmit(address(token));
        emit dTSLA.RedeemRequested(requestId, alice, 2e18);
        vm.prank(alice);
        token.sendRedeemRequest(2e18);

        vm.expectEmit(address(token));
        emit dTSLA.RedeemFulfilled(requestId, alice, 200e6);
        _fulfill(requestId, 200e6);

        vm.expectEmit(address(token));
        emit dTSLA.Withdrawn(alice, 200e6);
        vm.prank(alice);
        token.withdraw();
    }

    /*//////////////////////////////////////////////////////////////
                                 PRICES
    //////////////////////////////////////////////////////////////*/

    function test_price_zeroCannotBeUsedToMint() public {
        bytes32 requestId = token.sendMintRequest(1_000_000_000e18);
        TSLA_FEED.set(0, block.timestamp);
        vm.expectRevert(dTSLA.dTSLA__InvalidPrice.selector);
        _fulfill(requestId, 1);
    }

    function test_price_revertsWhenNegative() public {
        USDC_FEED.set(-1, block.timestamp);
        vm.expectRevert(dTSLA.dTSLA__InvalidPrice.selector);
        token.getUsdcPrice();
    }

    function test_price_staleCannotBeUsedToMint() public {
        bytes32 requestId = token.sendMintRequest(1e18);
        TSLA_FEED.set(100e8, block.timestamp - 25 hours - 1);
        vm.expectRevert(dTSLA.dTSLA__StalePrice.selector);
        _fulfill(requestId, 1000e18);
    }

    function test_price_acceptedAtExactlyMaxAge() public {
        TSLA_FEED.set(100e8, block.timestamp - 25 hours);
        assertEq(token.getTSLAPrice(), 100e18);
    }

    /*//////////////////////////////////////////////////////////////
                               TRANSFERS
    //////////////////////////////////////////////////////////////*/

    function test_transfer_movesBalance() public {
        _giveTokens(alice, 5e18);
        vm.prank(alice);
        assertTrue(token.transfer(bob, 2e18));
        assertEq(token.balanceOf(alice), 3e18);
        assertEq(token.balanceOf(bob), 2e18);
    }

    function test_transfer_revertsWhenBalanceTooLow() public {
        _giveTokens(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 1e18, 2e18));
        token.transfer(bob, 2e18);
    }

    function test_transferFrom_spendsAllowance() public {
        _giveTokens(alice, 5e18);
        vm.prank(alice);
        token.approve(bob, 3e18);
        vm.prank(bob);
        assertTrue(token.transferFrom(alice, bob, 2e18));
        assertEq(token.balanceOf(bob), 2e18);
        assertEq(token.allowance(alice, bob), 1e18);
    }

    function test_transferFrom_revertsWithoutAllowance() public {
        _giveTokens(alice, 5e18);
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientAllowance.selector, bob, 0, 1e18));
        token.transferFrom(alice, bob, 1e18);
    }

    /*//////////////////////////////////////////////////////////////
                               REDEEMING
    //////////////////////////////////////////////////////////////*/

    function test_redeem_revertsBelowMinimum() public {
        _giveTokens(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(dTSLA.dTSLA__DOesNotMeetMinimumWithdrawlAmount.selector);
        token.sendRedeemRequest(0.99e18); // $99, and the minimum is $100
    }

    function test_usdcValue_goesUpWhenUsdcPriceGoesDown() public {
        USDC_FEED.set(0.5e8, block.timestamp); // $0.50
        assertEq(token.getUsdcValueOfUsd(100e18), 200e6); // $100 buys 200 USDC
    }

    function test_redeem_sendsOracleTheAmountInUsdcDecimals() public {
        _giveTokens(alice, 2e18);
        vm.prank(alice);
        token.sendRedeemRequest(2e18);

        FunctionsRequest.Request memory expected;
        expected.initializeRequestForInlineJavaScript("redeem source");
        string[] memory args = new string[](2);
        args[0] = "2000000000000000000"; // 2 dTSLA, 18 decimals
        args[1] = "200000000"; // 200 USDC, 6 decimals
        expected.setArgs(args);
        assertEq(MockRouter(ROUTER).lastData(), expected.encodeCBOR());
    }

    function test_redeem_successBurnsTokens() public {
        _giveTokens(alice, 5e18);
        vm.prank(alice);
        token.sendRedeemRequest(2e18);
        assertEq(token.balanceOf(alice), 3e18); // Taken up front, so alice can't spend them twice

        _fulfill(bytes32(uint256(2)), 200e6);
        assertEq(token.totalSupply(), 3e18);
        assertEq(token.getPendingWithdrawlAmount(alice), 200e6);
    }

    function test_redeem_failureReturnsTokens() public {
        _giveTokens(alice, 5e18);
        vm.prank(alice);
        token.sendRedeemRequest(2e18);

        _fulfill(bytes32(uint256(2)), 0);
        assertEq(token.balanceOf(alice), 5e18);
        assertEq(token.totalSupply(), 5e18);
        assertEq(token.getPendingWithdrawlAmount(alice), 0);
    }

    function test_redeem_pendingTokensStillNeedCollateral() public {
        _giveTokens(alice, 5e18);
        vm.prank(alice);
        token.sendRedeemRequest(5e18);

        // $1000 backs 5 tokens at 200%. Minting 5 more must fail, because
        // alice's 5 come back if her redemption fails.
        bytes32 requestId = token.sendMintRequest(5e18);
        vm.expectRevert(dTSLA.dTSLA__NotEnoughCollateral.selector);
        _fulfill(requestId, 1000e18);
    }

    function test_withdraw_revertsWhenContractHasNoUsdc() public {
        _giveTokens(alice, 2e18);
        vm.prank(alice);
        token.sendRedeemRequest(2e18);
        _fulfill(bytes32(uint256(2)), 200e6);

        vm.prank(alice);
        vm.expectRevert(
            abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, address(token), 0, 200e6)
        );
        token.withdraw();
        assertEq(token.getPendingWithdrawlAmount(alice), 200e6); // The claim survives the revert
    }

    /// @dev Redeems and withdraws at any price. The payout must never be worth more
    /// than the redeemed tokens, and rounding may cost less than 0.000001 USDC.
    function testFuzz_redeem_paysTokenValueRoundedDown(uint256 amount, uint256 tslaPrice, uint256 usdcPrice) public {
        amount = bound(amount, 100e18, 1_000_000e18);
        tslaPrice = bound(tslaPrice, 2e8, 10_000e8);
        usdcPrice = bound(usdcPrice, 0.5e8, 2e8);
        // forge-lint: disable-next-line(unsafe-typecast)
        TSLA_FEED.set(int256(tslaPrice), block.timestamp);
        // forge-lint: disable-next-line(unsafe-typecast)
        USDC_FEED.set(int256(usdcPrice), block.timestamp);

        _giveTokens(alice, amount);
        uint256 usdValue = token.getUsdValueOfTsla(amount);
        uint256 payout = token.getUsdcValueOfUsd(usdValue);
        USDC.mint(address(token), payout);

        vm.startPrank(alice);
        token.sendRedeemRequest(amount);
        vm.stopPrank();
        _fulfill(bytes32(uint256(2)), payout);
        vm.prank(alice);
        token.withdraw();

        assertEq(token.balanceOf(alice), 0);
        assertEq(USDC.balanceOf(alice), payout);
        // Cross-multiplied so the check itself does no rounding
        assertLe(payout * token.getUsdcPrice(), usdValue * 1e6);
        assertGt((payout + 1) * token.getUsdcPrice(), usdValue * 1e6);
    }

    function test_redeem_revertsWhenBalanceTooLow() public {
        _giveTokens(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 1e18, 2e18));
        token.sendRedeemRequest(2e18);
    }
}
