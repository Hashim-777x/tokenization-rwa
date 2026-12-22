//SPDX-License-Identifier: MIT
pragma solidity 0.8.25;
import {ConfirmedOwner} from "@chainlink/contracts/src/v0.8/shared/access/ConfirmedOwner.sol";
import {FunctionsClient} from "@chainlink/contracts/src/v0.8/functions/dev/v1_0_0/FunctionsClient.sol";
import {FunctionsRequest} from "@chainlink/contracts/src/v0.8/functions/dev/v1_0_0/libraries/FunctionsRequest.sol";
import {ERC20} from "openzeppelin-contracts/contracts/token/ERC20/ERC20.sol";
import {AggregatorV3Interface} from "@chainlink/contracts/src/v0.8/interfaces/AggregatorV3Interface.sol";
import {Strings} from "openzeppelin-contracts/contracts/utils/Strings.sol";

contract dTSLA is ConfirmedOwner, FunctionsClient, ERC20 {
    using FunctionsRequest for FunctionsRequest.Request;
    using Strings for uint256;

    error dTSLA__NotEnoughCollateral();
    error dTSLA__DOesNotMeetMinimumWithdrawlAmount();
    error dTSLA__FailedToTransferUSDC();
    error dTSLA__InvalidPrice();
    error dTSLA__StalePrice();
    error dTSLA__SecretsVersionNotSet();

    event MintRequested(bytes32 indexed requestId, address indexed requester, uint256 amountOfToken);
    event MintFulfilled(bytes32 indexed requestId, address indexed requester, uint256 amountOfToken);
    event RedeemRequested(bytes32 indexed requestId, address indexed requester, uint256 amountOfToken);
    event RedeemFulfilled(bytes32 indexed requestId, address indexed requester, uint256 usdcAmount);
    event RequestFailed(bytes32 indexed requestId, bytes err);
    event Withdrawn(address indexed user, uint256 usdcAmount);

    enum MinOrRedeem {
        mint,
        redeem
    }

    struct dTslaRequest {
        uint256 amountOfToken;
        address requester;
        MinOrRedeem minOrRedeem;
    }

    string private s_mintSourceCode; // The source code for the Chainlink Functions request
    uint256 private s_portfolioBalance; // Total supply of dTSLA tokens
    string private s_redeemSourceCode; // To track the amount for the most recent request

    uint8 constant donHostedSecretsSlotID = 0;
    uint64 private s_donHostedSecretsVersion; // Printed by functions/uploadSecrets.js after each upload

    mapping(bytes32 requestId => dTslaRequest request) private s_requestIdToRequest; // Mapping to track pending requests by their ID
    mapping(address user => uint256 pendingWithdrawlAmount) private s_userToWithdrawlAmount; // Mapping to track the amount of USDC a user can withdraw after redeeming dTSLA

    uint256 constant PRECISION = 1e18; // dTSLA amounts, prices and USD values have 18 decimals
    uint256 constant USDC_PRECISION = 1e6; // USDC has 6 decimals
    address constant SEPOLIA_FUNCTIONS_ROUTER = 0xb83E47C2bC239B3bf370bc41e1459A34b41238D0; // address for the Sepolia Oracle
    bytes32 constant DON_ID = hex"66756e2d657468657265756d2d7365706f6c69612d3100000000000000000000";
    uint32 constant GAS_LIMIT = 3_000_000; // Collateral ratio (e.g., 150% collateralization)
    uint256 constant COLLATERAL_RATIO = 200;
    uint256 constant COLLATERAL_PRECISION = 100; // Precision for collateral ratio calculations
    address constant SEPOLIA_TSLA_PRICE_FEED = 0xc59E3633BAAC79493d908e63626716e204A45EdF;
    address constant SEPOLIA_USDC_PRICE_FEED = 0xA2F78ab2355fe2f984D808B5CeE7FD0A93D5270E;
    address constant SEPOLIA_USDC = 0xbAEA218C8EE122960D54c63CF03C098723e82fB0; //0x0e9775857D16Ab2CCD25D380f3eFCED861d11153 // contract address for USDC on Sepolia testnet
    uint256 constant ADDITIONAL_FEED_PRECISION = 1e10; // Assuming the price feed returns price with 8 decimals
    uint256 constant MAX_PRICE_AGE = 25 hours; // The USDC feed updates at least every 24 hours, plus 1 hour of slack
    uint256 constant MINIMUM_WITHDRAWL_AMOUNT = 100e6; // Smallest redemption, in USDC (100 USDC)
    uint64 immutable i_subId; // Chainlink subscription ID for billing
    // The source code for the Chainlink Functions request to redeem

    constructor(string memory mintSourceCode, uint64 subId, string memory redeemSourceCode)
        ConfirmedOwner(msg.sender)
        FunctionsClient(SEPOLIA_FUNCTIONS_ROUTER)
        ERC20("dTSLA", "dTSLA")
    {
        s_mintSourceCode = mintSourceCode;
        i_subId = subId;
        s_redeemSourceCode = redeemSourceCode;
    }

    // Send a request to the Oracle to check the user's Alpaca account
    // The Oracle will perform an HTTP request to the Alpaca API and verify the stock purchase
    // The Oracle will then sign a cryptographic proof of the result and call _mintFulFillRequest()

    // Secrets uploaded to the DON expire, and every new upload gets a new version
    function setDonHostedSecretsVersion(uint64 version) external onlyOwner {
        s_donHostedSecretsVersion = version;
    }

    function sendMintRequest(uint256 amount) external onlyOwner returns (bytes32) {
        if (s_donHostedSecretsVersion == 0) {
            revert dTSLA__SecretsVersionNotSet();
        }
        FunctionsRequest.Request memory req;
        req.initializeRequestForInlineJavaScript(s_mintSourceCode);
        req.addDONHostedSecrets(donHostedSecretsSlotID, s_donHostedSecretsVersion);
        bytes32 requestId = _sendRequest(req.encodeCBOR(), i_subId, GAS_LIMIT, DON_ID);
        s_requestIdToRequest[requestId] = dTslaRequest(amount, msg.sender, MinOrRedeem.mint);
        emit MintRequested(requestId, msg.sender, amount);
        return requestId;
    }

    function _mintFulFillRequest(bytes32 requestId, bytes memory response) internal {
        uint256 amountOfTokensToMint = s_requestIdToRequest[requestId].amountOfToken;
        s_portfolioBalance = uint256(bytes32(response));

        // if TSLA collateral (how much TSLA we've bought) > dTSLA to mint -> mint
        // How much TSLA in $$$ do we have?
        // How much TSLA in $$$ are we minting?
        if (_getCollateralRatioAdjustedTotalBalance(amountOfTokensToMint) > s_portfolioBalance) {
            revert dTSLA__NotEnoughCollateral();
        }
        if (amountOfTokensToMint != 0) {
            _mint(s_requestIdToRequest[requestId].requester, amountOfTokensToMint);
        }
        emit MintFulfilled(requestId, s_requestIdToRequest[requestId].requester, amountOfTokensToMint);
    }

    function sendRedeemRequest(uint256 amountdTsla) external {
        uint256 amountTslaInUsdc = getUsdcValueOfUsd(getUsdValueOfTsla(amountdTsla)); // dTSLA -> USD -> USDC
        if (amountTslaInUsdc < MINIMUM_WITHDRAWL_AMOUNT) {
            revert dTSLA__DOesNotMeetMinimumWithdrawlAmount();
        }
        FunctionsRequest.Request memory req;
        req.initializeRequestForInlineJavaScript(s_redeemSourceCode);
        string[] memory args = new string[](2);
        args[0] = amountdTsla.toString();
        args[1] = amountTslaInUsdc.toString();
        req.setArgs(args);

        bytes32 requestId = _sendRequest(req.encodeCBOR(), i_subId, GAS_LIMIT, DON_ID);
        s_requestIdToRequest[requestId] = dTslaRequest(amountdTsla, msg.sender, MinOrRedeem.redeem);
        // Hold the tokens here until the oracle responds. The user can't spend them twice, and
        // they stay in totalSupply(), so mints in the meantime still count them as needing collateral.
        _transfer(msg.sender, address(this), amountdTsla);
        emit RedeemRequested(requestId, msg.sender, amountdTsla);
    }

    function _redeemFulFillRequest(bytes32 requestId, bytes memory response) internal {
        uint256 usdcAmount = uint256(bytes32(response)); // The redeem script must return USDC with 6 decimals
        if (usdcAmount == 0) {
            _failRequest(requestId, "");
            return;
        }
        dTslaRequest memory request = s_requestIdToRequest[requestId];
        _burn(address(this), request.amountOfToken);
        s_userToWithdrawlAmount[request.requester] += usdcAmount; // Track the amount of USDC the user can withdraw
        emit RedeemFulfilled(requestId, request.requester, usdcAmount);
    }

    function withdraw() external {
        uint256 amountToWithdraw = s_userToWithdrawlAmount[msg.sender];
        s_userToWithdrawlAmount[msg.sender] = 0; // Reset the pending withdrawal amount
        // In a real implementation, you would transfer USDC to the user here using an ERC20 transfer
        bool success = ERC20(0xbAEA218C8EE122960D54c63CF03C098723e82fB0).transfer(msg.sender, amountToWithdraw); // Example: Transfer USDC to the user
        if (!success) {
            revert dTSLA__FailedToTransferUSDC();
        }
        emit Withdrawn(msg.sender, amountToWithdraw);
    }

    // This function is called by the Chainlink Oracle when it has the result of the request
    function fulfillRequest(bytes32 requestId, bytes memory response, bytes memory err) internal override {
        if (err.length > 0) {
            _failRequest(requestId, err);
        } else if (s_requestIdToRequest[requestId].minOrRedeem == MinOrRedeem.mint) {
            _mintFulFillRequest(requestId, response);
        } else {
            _redeemFulFillRequest(requestId, response);
        }
    }

    // Nothing was minted for a failed mint, but a failed redemption must return the held tokens
    function _failRequest(bytes32 requestId, bytes memory err) internal {
        dTslaRequest memory request = s_requestIdToRequest[requestId];
        if (request.minOrRedeem == MinOrRedeem.redeem) {
            _transfer(address(this), request.requester, request.amountOfToken);
        }
        emit RequestFailed(requestId, err);
    }

    function _getCollateralRatioAdjustedTotalBalance(uint256 amountOfTokensToMint) internal view returns (uint256) {
        // For simplicity, let's assume 1 dTSLA token represents $100 worth of TSLA shares
        // and we require a collateral ratio of 150% to ensure safety.
        uint256 calculatedCollateralValue = getCalculatedNewTotalValue(amountOfTokensToMint); // Value of the dTSLA tokens in USD
        return (calculatedCollateralValue * COLLATERAL_RATIO) / COLLATERAL_PRECISION; // Adjust for collateral ratio
    }

    function getCalculatedNewTotalValue(uint256 amountOfTokensToMint) public view returns (uint256) {
        return ((totalSupply() + amountOfTokensToMint) * getTSLAPrice() / PRECISION); // Assuming price feed returns price with 18 decimals
    }

    function getUsdcValueOfUsd(uint256 usdAmount) public view returns (uint256) {
        // usdAmount and the price have 18 decimals, so those cancel out and the result has USDC's 6
        return (usdAmount * USDC_PRECISION) / getUsdcPrice();
    }

    function getUsdValueOfTsla(uint256 tslaAmount) public view returns (uint256) {
        return (tslaAmount * getTSLAPrice()) / PRECISION; // Convert dTSLA amount to USD value
    }

    function getTSLAPrice() public view returns (uint256) {
        return _getPrice(SEPOLIA_TSLA_PRICE_FEED); // Example: $700 per TSLA share, with 18 decimals
    }

    function getUsdcPrice() public view returns (uint256) {
        return _getPrice(SEPOLIA_USDC_PRICE_FEED); // Example: $1 per USDC, with 18 decimals
    }

    // Reads a Chainlink feed, rejecting prices that are zero, negative or too old
    function _getPrice(address feed) internal view returns (uint256) {
        (, int256 price,, uint256 updatedAt,) = AggregatorV3Interface(feed).latestRoundData();
        if (price <= 0) {
            revert dTSLA__InvalidPrice();
        }
        if (block.timestamp - updatedAt > MAX_PRICE_AGE) {
            revert dTSLA__StalePrice();
        }
        // casting to 'uint256' is safe because price is checked to be positive above
        // forge-lint: disable-next-line(unsafe-typecast)
        return uint256(price) * ADDITIONAL_FEED_PRECISION;
    }

    function getRequest(bytes32 requestId) public view returns (dTslaRequest memory) {
        return s_requestIdToRequest[requestId];
    }

    function getPendingWithdrawlAmount(address user) public view returns (uint256) {
        return s_userToWithdrawlAmount[user];
    }

    function getPortfolioBalance() public view returns (uint256) {
        return s_portfolioBalance;
    }

    function getSubId() public view returns (uint64) {
        return i_subId;
    }

    function getMintSourceCode() public view returns (string memory) {
        return s_mintSourceCode;
    }

    function getRedeemSourceCode() public view returns (string memory) {
        return s_redeemSourceCode;
    }

    function getCollateralRatio() public pure returns (uint256) {
        return COLLATERAL_RATIO;
    }

    function getCollateralPrecision() public pure returns (uint256) {
        return COLLATERAL_PRECISION;
    }
}
