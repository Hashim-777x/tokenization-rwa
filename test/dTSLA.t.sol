// SPDX-License-Identifier: MIT
pragma solidity 0.8.25;

import {Test} from "forge-std/Test.sol";
import {IERC20Errors} from "openzeppelin-contracts/contracts/interfaces/draft-IERC6093.sol";
import {FunctionsClient} from "@chainlink/contracts/src/v0.8/functions/dev/v1_0_0/FunctionsClient.sol";
import {dTSLA} from "../src/dTSLA.sol";
import {MockRouter} from "./mocks/MockRouter.sol";
import {MockPriceFeed} from "./mocks/MockPriceFeed.sol";
import {MockUSDC} from "./mocks/MockUSDC.sol";

contract dTSLATest is Test {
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
    }

    /*//////////////////////////////////////////////////////////////
                                HELPERS
    //////////////////////////////////////////////////////////////*/

    function _fulfill(bytes32 requestId, uint256 value) private {
        vm.prank(ROUTER);
        token.handleOracleFulfillment(requestId, abi.encode(value), "");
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
        assertEq(token.getUsdcValueOfUsd(100e18), 200e18); // $100 buys 200 USDC
    }

    function test_redeem_revertsWhenBalanceTooLow() public {
        _giveTokens(alice, 1e18);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(IERC20Errors.ERC20InsufficientBalance.selector, alice, 1e18, 2e18));
        token.sendRedeemRequest(2e18);
    }
}
