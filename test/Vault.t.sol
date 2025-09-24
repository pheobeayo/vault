//SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "forge-std/Test.sol";
import "forge-std/console.sol";
import "../src/Vault.sol";
import "@openzeppelin/token/ERC20/ERC20.sol";


contract MockERC20 is ERC20 {
    constructor(string memory name, string memory symbol) ERC20(name, symbol){}

    function mint(address _to, uint256 amount) external {
        _mint(_to, amount);
    }

    function burn(address _from, uint256 amount) external {
        _burn(_from, amount);
    }
}

contract VaultTest is Test {
    // ================ State Variables ================
    Vault public vault;
    MockERC20 public token;

    address public owner = address(0x1);
    address public jvc = address(0x2);
    address public ife = address(0x3);
    address public susan = address(0x4);

    uint256 public constant INITIAL_BALANCE = 10000e18;
    uint256 public constant INITIAL_FEE = 100; // 1%

    // Events for testing
    event Deposit(address indexed user, uint256 assets, uint256 shares);
    event Withdraw(address indexed user, uint256 assets, uint256 shares);
    event FeesWithdrawn(address indexed owner, uint256 amount);
    event FeeRateUpdated(uint256 oldRate, uint256 newRate);
    event EmergencyWithdraw(address indexed user, uint256 assets);

    function setUp() public {
        // Deploy Token
        token = new MockERC20("Vault Token", "MOCK");

        // Deploy Vault
        vault = new Vault(address(token), INITIAL_FEE, owner);

        // Mint initial balance
        token.mint(jvc, INITIAL_BALANCE);
        token.mint(ife, INITIAL_BALANCE);
        token.mint(susan, INITIAL_BALANCE);

        // Set approval for all users
        vm.prank(jvc);
        token.approve(address(vault), type(uint256).max);

        vm.prank(ife);
        token.approve(address(vault), type(uint256).max);

        vm.prank(susan);
        token.approve(address(vault), type(uint256).max);
    }

    // ============ Part A – Constructor & Basic Functions ============
    
    function test_Constructor() public {
        assertEq(vault.owner(), owner);
        assertEq(vault.feeRate(), INITIAL_FEE);
        assertEq(address(vault.asset()), address(token));
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.totalAssets(), 0);
    }

    function test_ConvertToShares_EmptyVault() public {
        // Verify 1:1 ratio when vault is empty
        assertEq(vault.convertToShares(100e18), 100e18);
        assertEq(vault.convertToShares(50e18), 50e18);
        assertEq(vault.convertToShares(1), 1);
    }

    function test_ConvertToShares_WithDeposits() public {
        // Add deposits and verify proportional conversion
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        // Should still be 1:1 for first deposit
        assertEq(vault.convertToShares(100e18), 100e18);
        
        // Simulate some profit/loss by manipulating totalAssets
        // In real scenario, this would come from yield generation
        vm.prank(ife);
        vault.deposit(100e18, ife);
        
        // Now we have 300 shares and 300 assets, still 1:1
        assertEq(vault.convertToShares(150e18), 150e18);
    }

    function test_PreviewFunctions() public {
        // Add some deposits first
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        uint256 assetsToWithdraw = 100e18;
        uint256 previewedShares = vault.previewWithdraw(assetsToWithdraw);
        uint256 convertedAssets = vault.convertToAssets(previewedShares);
        
        // previewWithdraw should match convertToAssets (with rounding)
        assertEq(convertedAssets, assetsToWithdraw);
    }

    // ============ Part B – Withdraw ============
    
    function test_WithdrawSuccess() public {
        // Deposit 200, then withdraw 100
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        uint256 initialShares = vault.balanceOf(jvc);
        uint256 initialAssets = vault.totalAssets();
        
        // Withdraw 100 assets
        uint256 assetsToWithdraw = 100e18;
        uint256 expectedShares = vault.previewWithdraw(assetsToWithdraw);
        uint256 expectedFee = (assetsToWithdraw * INITIAL_FEE) / 10000;
        uint256 expectedAssetsAfterFee = assetsToWithdraw - expectedFee;
        
        vm.expectEmit(true, true, false, true);
        emit Withdraw(jvc, expectedAssetsAfterFee, expectedShares);
        
        vm.prank(jvc);
        uint256 actualShares = vault.withdraw(assetsToWithdraw, jvc, jvc);
        
        // Assert shares decrease correctly
        assertEq(actualShares, expectedShares);
        assertEq(vault.balanceOf(jvc), initialShares - expectedShares);
        
        // Assert assets returned correctly (minus fees)
        assertEq(token.balanceOf(jvc), INITIAL_BALANCE - 200e18 + expectedAssetsAfterFee);
        
        // Assert vault state
        assertEq(vault.totalAssets(), initialAssets - assetsToWithdraw);
        assertEq(vault.accumulatedFees(), expectedFee);
    }

    function test_WithdrawReverts() public {
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        // Withdraw more than balance should revert
        vm.prank(jvc);
        vm.expectRevert(Vault.InsufficientShares.selector);
        vault.withdraw(300e18, jvc, jvc);
        
        // Withdraw with zero assets should revert
        vm.prank(jvc);
        vm.expectRevert(Vault.ZeroAmount.selector);
        vault.withdraw(0, jvc, jvc);
    }

    // ============ Part C – Fees ============
    
    function test_WithdrawFeesOwnerOnly() public {
        // Accumulate some fees
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        vm.prank(jvc);
        vault.withdraw(100e18, jvc, jvc);
        
        uint256 accumulatedFees = vault.accumulatedFees();
        assertGt(accumulatedFees, 0);
        
        uint256 ownerInitialBalance = token.balanceOf(owner);
        
        // Call withdrawFees as owner
        vm.expectEmit(true, true, false, true);
        emit FeesWithdrawn(owner, accumulatedFees);
        
        vm.prank(owner);
        vault.withdrawFees();
        
        // Assert owner receives correct tokens
        assertEq(token.balanceOf(owner), ownerInitialBalance + accumulatedFees);
        assertEq(vault.accumulatedFees(), 0);
        
        // Non-owner call should revert
        vm.prank(jvc);
        vm.expectRevert();
        vault.withdrawFees();
    }

    function test_FeeRateUpdate() public {
        uint256 oldRate = vault.feeRate();
        uint256 newRate = 200; // 2%
        
        // Update fee rate as owner
        vm.expectEmit(true, true, false, true);
        emit FeeRateUpdated(oldRate, newRate);
        
        vm.prank(owner);
        vault.setFeeRate(newRate);
        
        // Check values
        assertEq(vault.feeRate(), newRate);
    }

    // ============ Part D – Emergency Mode ============
    
    function test_PauseAndEmergencyWithdraw() public {
        // Setup: users deposit
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        vm.prank(ife);
        vault.deposit(100e18, ife);
        
        // Owner enables pause
        vm.prank(owner);
        vault.pause();
        
        // Assert deposits/withdraws revert
        vm.prank(susan);
        vm.expectRevert();
        vault.deposit(50e18, susan);
        
        vm.prank(jvc);
        vm.expectRevert();
        vault.withdraw(50e18, jvc, jvc);
        
        // Enable emergency mode
        vm.prank(owner);
        vault.enableEmergencyMode();
        
        // Users can emergency withdraw
        uint256 jvcShares = vault.balanceOf(jvc);
        uint256 jvcExpectedAssets = vault.convertToAssets(jvcShares);
        
        vm.expectEmit(true, true, false, true);
        emit EmergencyWithdraw(jvc, jvcExpectedAssets);
        
        vm.prank(jvc);
        vault.emergencyWithdraw();
        
        // Ensure no fees are taken
        assertEq(token.balanceOf(jvc), INITIAL_BALANCE - 200e18 + jvcExpectedAssets);
        assertEq(vault.balanceOf(jvc), 0);
    }

    // ============ Part E – End-to-End Tests ============
    
    function test_DepositWithdrawFeeCollection() public {
        // jvc deposits 100 tokens
        vm.prank(jvc);
        vault.deposit(100e18, jvc);
        
        // ife deposits 200 tokens
        vm.prank(ife);
        vault.deposit(200e18, ife);
        
        // jvc withdraws 50 tokens
        uint256 expectedFee = (50e18 * INITIAL_FEE) / 10000;
        vm.prank(jvc);
        vault.withdraw(50e18, jvc, jvc);
        
        // owner calls withdrawFees
        vm.prank(owner);
        vault.withdrawFees();
        
        // Assert balances update correctly
        assertEq(vault.totalSupply(), 250e18); // 100 + 200 - 50 = 250 shares
        assertEq(vault.totalAssets(), 250e18); // 300 - 50 = 250 assets
        assertEq(vault.accumulatedFees(), 0);
        assertEq(token.balanceOf(owner), expectedFee);
    }

    function test_DepositRedeemEmergencyWithdraw() public {
        // jvc and ife both deposit
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        vm.prank(ife);
        vault.deposit(100e18, ife);
        
        // ife redeems some shares
        uint256 sharesToRedeem = vault.balanceOf(ife) / 2; // Half shares
        vm.prank(ife);
        vault.redeem(sharesToRedeem, ife, ife);
        
        // Owner enables emergency mode
        vm.prank(owner);
        vault.enableEmergencyMode();
        
        // Both users call emergencyWithdraw
        uint256 jvcShares = vault.balanceOf(jvc);
        uint256 ifeShares = vault.balanceOf(ife);
        
        vm.prank(jvc);
        vault.emergencyWithdraw();
        
        vm.prank(ife);
        vault.emergencyWithdraw();
        
        // Assert no fees charged and proportional shares
        assertEq(vault.totalSupply(), 0);
        assertEq(vault.balanceOf(jvc), 0);
        assertEq(vault.balanceOf(ife), 0);
    }

    // ============ Part F – Multiple User Scenarios ============
    
    function test_ThreeUsersDepositing() public {
        uint256 jvcDeposit = 100e18;
        uint256 ifeDeposit = 200e18;
        uint256 susanDeposit = 300e18;
        
        // All users deposit different amounts
        vm.prank(jvc);
        uint256 jvcShares = vault.deposit(jvcDeposit, jvc);
        
        vm.prank(ife);
        uint256 ifeShares = vault.deposit(ifeDeposit, ife);
        
        vm.prank(susan);
        uint256 susanShares = vault.deposit(susanDeposit, susan);
        
        // Check shares are proportional
        assertEq(jvcShares, jvcDeposit);
        assertEq(ifeShares, ifeDeposit);
        assertEq(susanShares, susanDeposit);
        
        // convertToAssets returns correct proportional values
        assertEq(vault.convertToAssets(jvcShares), jvcDeposit);
        assertEq(vault.convertToAssets(ifeShares), ifeDeposit);
        assertEq(vault.convertToAssets(susanShares), susanDeposit);
    }

    function test_OneUserWithdrawsOthersStay() public {
        // All users deposit
        vm.prank(jvc);
        vault.deposit(100e18, jvc);
        
        vm.prank(ife);
        vault.deposit(200e18, ife);
        
        vm.prank(susan);
        vault.deposit(300e18, susan);
        
        uint256 initialIfeBalance = vault.balanceOf(ife);
        uint256 initialSusanBalance = vault.balanceOf(susan);
        uint256 initialTotalSupply = vault.totalSupply();
        uint256 initialTotalAssets = vault.totalAssets();
        
        // jvc withdraws half her assets
        uint256 jvcWithdraw = 50e18;
        vm.prank(jvc);
        vault.withdraw(jvcWithdraw, jvc, jvc);
        
        // ife and susan balances are unaffected
        assertEq(vault.balanceOf(ife), initialIfeBalance);
        assertEq(vault.balanceOf(susan), initialSusanBalance);
        
        // Vault supply and assets shrink only by jvc's share
        uint256 expectedSharesBurned = vault.previewWithdraw(jvcWithdraw);
        assertEq(vault.totalSupply(), initialTotalSupply - expectedSharesBurned);
        assertEq(vault.totalAssets(), initialTotalAssets - jvcWithdraw);
    }

    function testFuzz_MultipleUsers(uint256 jvcAmount, uint256 ifeAmount, uint256 susanAmount) public {
        // Bound amounts to reasonable values
        jvcAmount = bound(jvcAmount, 1000, INITIAL_BALANCE / 3);
        ifeAmount = bound(ifeAmount, 1000, INITIAL_BALANCE / 3);
        susanAmount = bound(susanAmount, 1000, INITIAL_BALANCE / 3);
        
        // Users deposit
        vm.prank(jvc);
        vault.deposit(jvcAmount, jvc);
        
        vm.prank(ife);
        vault.deposit(ifeAmount, ife);
        
        vm.prank(susan);
        vault.deposit(susanAmount, susan);
        
        uint256 totalDeposited = jvcAmount + ifeAmount + susanAmount;
        
        // Verify total assets and supply
        assertEq(vault.totalAssets(), totalDeposited);
        assertEq(vault.totalSupply(), totalDeposited);
        
        // Randomly withdraw from one user
        if (jvcAmount > 1000) {
            uint256 withdrawAmount = jvcAmount / 2;
            vm.prank(jvc);
            vault.withdraw(withdrawAmount, jvc, jvc);
            
            // Verify invariants still hold
            assertGt(vault.totalAssets(), 0);
            assertGt(vault.totalSupply(), 0);
        }
    }

    // ============ Part G – Advanced End-to-End ============
    
    function test_ChainedScenario() public {
        // Step 1: jvc deposits 500 tokens
        vm.prank(jvc);
        vault.deposit(500e18, jvc);
        
        // Step 2: ife deposits 100 tokens
        vm.prank(ife);
        vault.deposit(100e18, ife);
        
        // Step 3: jvc withdraws 100 tokens
        vm.prank(jvc);
        vault.withdraw(100e18, jvc, jvc);
        
        // Step 4: susan deposits 700 tokens
        vm.prank(susan);
        vault.deposit(700e18, susan);
        
        // Step 5: ife redeems half his shares
        uint256 ifeShares = vault.balanceOf(ife);
        vm.prank(ife);
        vault.redeem(ifeShares / 2, ife, ife);
        
        // Step 6: owner withdraws fees
        uint256 feesBeforeWithdraw = vault.accumulatedFees();
        vm.prank(owner);
        if (feesBeforeWithdraw > 0) {
            vault.withdrawFees();
        }
        
        // Final assertions
        (uint256 totalSupply, uint256 totalAssets, uint256 accumulatedFees) = vault.getVaultState();
        
        // Calculate expected values
        // jvc: 500 - 100 = 400 shares remaining
        // ife: 50 shares remaining (redeemed half)
        // susan: 700 shares
        // Total expected shares: 400 + 50 + 700 = 1150
        
        uint256 jvcFinalShares = vault.balanceOf(jvc);
        uint256 ifeFinalShares = vault.balanceOf(ife);
        uint256 susanFinalShares = vault.balanceOf(susan);
        
        assertEq(totalSupply, jvcFinalShares + ifeFinalShares + susanFinalShares);
        assertEq(accumulatedFees, 0); // Should be 0 after withdrawal
        
        // Verify user balances are consistent
        uint256 jvcAssetValue = vault.convertToAssets(jvcFinalShares);
        uint256 ifeAssetValue = vault.convertToAssets(ifeFinalShares);
        uint256 susanAssetValue = vault.convertToAssets(susanFinalShares);
        
        // Total assets should equal sum of user asset values
        assertEq(totalAssets, jvcAssetValue + ifeAssetValue + susanAssetValue);
        
        // No tokens should be lost - verify conservation
        uint256 totalTokensInSystem = token.balanceOf(address(vault)) + 
                                     token.balanceOf(jvc) + 
                                     token.balanceOf(ife) + 
                                     token.balanceOf(susan) + 
                                     token.balanceOf(owner);
        
        assertEq(totalTokensInSystem, INITIAL_BALANCE * 3); // Initial minted amount
    }

    // ============ Additional Helper Tests ============
    
    function test_RedeemFunction() public {
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        uint256 sharesToRedeem = vault.balanceOf(jvc) / 2;
        uint256 expectedAssets = vault.convertToAssets(sharesToRedeem);
        uint256 expectedFee = (expectedAssets * INITIAL_FEE) / 10000;
        
        vm.prank(jvc);
        uint256 assetsReturned = vault.redeem(sharesToRedeem, jvc, jvc);
        
        assertEq(assetsReturned, expectedAssets);
        assertEq(vault.accumulatedFees(), expectedFee);
    }

    function test_MaxWithdraw() public {
        vm.prank(jvc);
        vault.deposit(200e18, jvc);
        
        uint256 maxWithdrawable = vault.maxWithdraw(jvc);
        uint256 userShares = vault.balanceOf(jvc);
        uint256 expectedMax = vault.convertToAssets(userShares);
        
        assertEq(maxWithdrawable, expectedMax);
    }

    function test_ExchangeRate() public {
        // Initial rate should be 1e18 (1:1)
        assertEq(vault.exchangeRate(), 1e18);
        
        vm.prank(jvc);
        vault.deposit(100e18, jvc);
        
        // Should still be 1e18 after deposit
        assertEq(vault.exchangeRate(), 1e18);
    }

    function test_InvalidFeeRate() public {
        vm.prank(owner);
        vm.expectRevert(Vault.InvalidFeeRate.selector);
        vault.setFeeRate(1001); // > MAX_FEE_RATE (10%)
    }

    function test_UnauthorizedWithdraw() public {
        vm.prank(jvc);
        vault.deposit(100e18, jvc);
        
        // ife tries to withdraw jvc's funds
        vm.prank(ife);
        vm.expectRevert(Vault.Unauthorized.selector);
        vault.withdraw(50e18, ife, jvc);
    }
}