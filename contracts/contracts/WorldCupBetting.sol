// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import "@openzeppelin/contracts/access/Ownable.sol";
import "@openzeppelin/contracts/utils/math/Math.sol";

interface IReputationSystem {
    function updateReputation(address user, bool correct) external;
    function getReputation(address user) external view returns (uint256);
}

contract WorldCupBetting is ReentrancyGuard, Ownable {
    using SafeERC20 for IERC20;

    enum MarketStatus {
        Open,
        Closed,
        Resolved,
        Cancelled
    }

    struct Market {
        uint256 id;
        string question;
        string description;
        string[] outcomes;
        uint256 resolutionTime;
        address arbitrator;
        address creator;
        MarketStatus status;
        uint256 winningOutcome;
        address tokenAddress;
        uint256 totalVolume;
    }

    struct Bet {
        uint256 id;
        address bettor;
        uint256 marketId;
        uint256 outcomeIndex;
        uint256 amount;
        uint256 shares;
        uint256 timestamp;
        bool claimed;
    }

    IReputationSystem public reputationSystem;
    uint256 public marketCount;
    uint256 public betCount;
    uint256 public constant PLATFORM_FEE = 2;
    uint256 public constant FEE_DENOMINATOR = 100;

    mapping(uint256 => Market) private _markets;
    mapping(uint256 => mapping(uint256 => uint256)) public outcomePools;
    mapping(uint256 => mapping(uint256 => uint256)) public outcomeShares;
    mapping(uint256 => Bet) public _bets;
    mapping(address => uint256[]) private _userBets;
    mapping(uint256 => uint256[]) private _marketBets;
    mapping(uint256 => bool) public positionsForSale;
    mapping(uint256 => uint256) public positionPrices;
    mapping(address => uint256) private _collectedFees;
    mapping(address => bool) private _allowedTokens;

    event MarketCreated(uint256 indexed marketId, address indexed creator, string question);
    event BetPlaced(uint256 indexed betId, uint256 indexed marketId, address indexed bettor, uint256 amount);
    event MarketResolved(uint256 indexed marketId, uint256 winningOutcome);
    event WinningsClaimed(uint256 indexed betId, address indexed claimer, uint256 amount);
    event PositionListed(uint256 indexed betId, uint256 price);
    event PositionSold(uint256 indexed betId, address seller, address buyer, uint256 price);
    event ListingCancelled(uint256 indexed betId);
    event FeesWithdrawn(address indexed token, uint256 amount, address indexed to);

    constructor(address _reputationSystem) Ownable(msg.sender) {
        reputationSystem = IReputationSystem(_reputationSystem);
    }

    function addAllowedToken(address _tokenAddress) public onlyOwner {
        _allowedTokens[_tokenAddress] = true;
    }
    function createMarket(
        string memory _question,
        string memory _description,
        string[] memory _outcomes,
        uint256 _resolutionTime,
        address _arbitrator,
        address _tokenAddress
    ) external returns (uint256) {
        require(_outcomes.length >= 2, "Min 2 outcomes");
        require(_resolutionTime > block.timestamp, "Resolution in past");
        require(_arbitrator != address(0), "Zero arbitrator");
        require(bytes(_question).length > 0, "Empty question");
        require(_tokenAddress == address(0) || _allowedTokens[_tokenAddress], "Token is not allowed");

        marketCount++;

        Market storage m = _markets[marketCount];
        m.id = marketCount;
        m.question = _question;
        m.description = _description;
        m.resolutionTime = _resolutionTime;
        m.arbitrator = _arbitrator;
        m.creator = msg.sender;
        m.status = MarketStatus.Open;
        m.tokenAddress = _tokenAddress;

        for (uint256 i = 0; i < _outcomes.length; i++) {
            m.outcomes.push(_outcomes[i]);
        }

        emit MarketCreated(marketCount, msg.sender, _question);
        return marketCount;
    }

    function placeBet(
        uint256 _marketId,
        uint256 _outcomeIndex,
        uint256 _amount,
        uint256 _minShares
    ) external payable nonReentrant returns (uint256) {
        Market storage market = _markets[_marketId];

        require(market.status == MarketStatus.Open, "Market closed");
        require(block.timestamp < market.resolutionTime, "Market closed");
        require(_outcomeIndex < market.outcomes.length, "Invalid outcome");
        require(_amount > 0, "Amount must be > 0");

        if (market.tokenAddress == address(0)) {
            require(msg.value == _amount, "Incorrect ETH amount");
        } else {
            require(msg.value == 0, "No ETH for ERC20 market");
            IERC20(market.tokenAddress).safeTransferFrom(msg.sender, address(this), _amount);
        }

        uint256 shares = _calculateShares(_marketId, _outcomeIndex, _amount, market.totalVolume);
        require(shares >= _minShares, "Slippage exceeded");

        betCount++;
        Bet storage bet = _bets[betCount];
        bet.id = betCount;
        bet.bettor = msg.sender;
        bet.marketId = _marketId;
        bet.outcomeIndex = _outcomeIndex;
        bet.amount = _amount;
        bet.shares = shares;
        bet.timestamp = block.timestamp;

        outcomePools[_marketId][_outcomeIndex] += _amount;
        outcomeShares[_marketId][_outcomeIndex] += shares;
        market.totalVolume += _amount;

        _userBets[msg.sender].push(betCount);
        _marketBets[_marketId].push(betCount);

        emit BetPlaced(betCount, _marketId, msg.sender, _amount);
        return betCount;
    }

    function resolveMarket(uint256 _marketId, uint256 _winningOutcome) external {
        Market storage market = _markets[_marketId];

        require(msg.sender == market.arbitrator, "Only arbitrator");
        require(block.timestamp >= market.resolutionTime, "Too early");
        require(_winningOutcome < market.outcomes.length, "Invalid outcome");
        require(market.status == MarketStatus.Open, "Already resolved");

        market.status = MarketStatus.Resolved;
        market.winningOutcome = _winningOutcome;

        emit MarketResolved(_marketId, _winningOutcome);
    }

    function claimWinnings(uint256 _betId) external nonReentrant {
        Bet storage bet = _bets[_betId];
        Market storage market = _markets[bet.marketId];

        require(msg.sender == bet.bettor, "Not your bet");
        require(!bet.claimed, "Already claimed");
        require(market.status == MarketStatus.Resolved, "Market not resolved");

        bool isWinner = bet.outcomeIndex == market.winningOutcome;

        bet.claimed = true;

        try reputationSystem.updateReputation(msg.sender, isWinner) {} catch {}

        if (!isWinner) {
            emit WinningsClaimed(_betId, msg.sender, 0);
            return;
        }

        uint256 totalWinningShares = outcomeShares[bet.marketId][market.winningOutcome];

        uint256 payout = (bet.shares * market.totalVolume) / totalWinningShares;
        uint256 fee = (payout * PLATFORM_FEE) / FEE_DENOMINATOR;
        uint256 netPayout = payout - fee;

        _collectedFees[market.tokenAddress] += fee;

        if (market.tokenAddress == address(0)) {
            (bool ok, ) = payable(msg.sender).call{ value: netPayout }("");
            require(ok, "ETH transfer failed");
        } else {
            IERC20(market.tokenAddress).safeTransfer(msg.sender, netPayout);
        }

        emit WinningsClaimed(_betId, msg.sender, netPayout);
    }

    function listPosition(uint256 _betId, uint256 _price) external {
        Bet storage bet = _bets[_betId];

        require(_markets[bet.marketId].status == MarketStatus.Open, "Market is not open");
        require(msg.sender == bet.bettor, "Not your bet");
        require(!bet.claimed, "Already claimed");
        require(_price > 0, "Price must be > 0");

        positionsForSale[_betId] = true;
        positionPrices[_betId] = _price;

        emit PositionListed(_betId, _price);
    }

    function cancelListing(uint256 _betId) external {
        require(positionsForSale[_betId], "Not listed");
        require(_bets[_betId].bettor == msg.sender, "Not owner");

        positionsForSale[_betId] = false;
        positionPrices[_betId] = 0;

        emit ListingCancelled(_betId);
    }

    function buyPosition(uint256 _betId) external payable nonReentrant {
        require(positionsForSale[_betId], "Not listed");
        Bet storage bet = _bets[_betId];

        require(_markets[bet.marketId].status == MarketStatus.Open, "Market is not open");

        Market storage market = _markets[bet.marketId];
        address seller = bet.bettor;
        uint256 price = positionPrices[_betId];

        bet.bettor = msg.sender;
        positionsForSale[_betId] = false;
        _userBets[msg.sender].push(_betId);

        if (market.tokenAddress == address(0)) {
            require(msg.value >= price, "Insufficient ETH");
            (bool ok, ) = payable(seller).call{ value: price }("");
            require(ok, "Payment failed");

            if (msg.value > price) {
                (bool refund, ) = payable(msg.sender).call{ value: msg.value - price }("");
                require(refund, "Refund failed");
            }
        } else {
            require(msg.value == 0, "No ETH for ERC20 market");
            IERC20(market.tokenAddress).safeTransferFrom(msg.sender, seller, price);
        }

        emit PositionSold(_betId, seller, msg.sender, price);
    }

    function withdrawFees(address _tokenAddress) external onlyOwner nonReentrant {
        uint256 fees = _collectedFees[_tokenAddress];
        require(fees > 0, "No fees");

        _collectedFees[_tokenAddress] = 0;

        if (_tokenAddress == address(0)) {
            (bool ok, ) = payable(owner()).call{ value: fees }("");
            require(ok, "ETH transfer failed");
        } else {
            IERC20(_tokenAddress).safeTransfer(owner(), fees);
        }

        emit FeesWithdrawn(_tokenAddress, fees, owner());
    }

    function getAvailableFees(address _tokenAddress) external view returns (uint256) {
        return _collectedFees[_tokenAddress];
    }

    function calculateShares(uint256 _marketId, uint256 _outcomeIndex, uint256 _amount) public view returns (uint256) {
        Market storage market = _markets[_marketId];
        return _calculateShares(_marketId, _outcomeIndex, _amount, market.totalVolume);
    }
    function _calculateShares(
        uint256 _marketId,
        uint256 _outcomeIndex,
        uint256 _amount,
        uint256 _totalPool
    ) private view returns (uint256) {
        uint256 currentPool = outcomePools[_marketId][_outcomeIndex];
        if (currentPool == 0) return _amount * 100;

        uint256 newPool = currentPool + _amount;

        return (_amount * 100 * _totalPool) / (newPool * currentPool);
    }

    function getPrice(uint256 _marketId, uint256 _outcomeIndex) public view returns (uint256) {
        uint256 pool = outcomePools[_marketId][_outcomeIndex];
        uint256 total = _markets[_marketId].totalVolume;

        if (total == 0) return 50;
        return (pool * 100) / total;
    }

    function getTotalPool(uint256 _marketId) public view returns (uint256) {
        return _markets[_marketId].totalVolume;
    }
    function getUserBets(address _user) external view returns (uint256[] memory) {
        return _userBets[_user];
    }

    function getMarketBets(uint256 _marketId) external view returns (uint256[] memory) {
        return _marketBets[_marketId];
    }

    function getMarket(
        uint256 _marketId
    )
        external
        view
        returns (
            uint256 id,
            string memory question,
            string memory description,
            string[] memory outcomes,
            uint256 resolutionTime,
            address arbitrator,
            address creator,
            MarketStatus status,
            uint256 totalVolume,
            address tokenAddress
        )
    {
        Market storage m = _markets[_marketId];
        return (
            m.id,
            m.question,
            m.description,
            m.outcomes,
            m.resolutionTime,
            m.arbitrator,
            m.creator,
            m.status,
            m.totalVolume,
            m.tokenAddress
        );
    }
}
