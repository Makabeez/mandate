// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

import {MandateAccount} from "./MandateAccount.sol";

/// @title MandateFactory
/// @notice Deploys MandateAccounts and indexes them for the public leaderboard.
contract MandateFactory {
    address public immutable usdc;
    address[] public allMandates;
    mapping(address => address[]) internal _byOwner;
    mapping(address => address[]) internal _byAgent;
    mapping(address => bool) public isMandate;

    event MandateCreated(address indexed owner, address indexed agent, address mandate, MandateAccount.Limits limits);

    error ZeroAddress();
    error NotAContract();

    constructor(address usdc_) {
        // A factory with no USDC would deploy only reverting creates.
        if (usdc_ == address(0)) revert ZeroAddress();
        // F-02: a USDC address with no code would make every account it creates unusable.
        if (usdc_.code.length == 0) revert NotAContract();
        usdc = usdc_;
    }

    /// @notice Deploys a MandateAccount owned by the caller.
    /// @dev Uses CREATE2 with a salt taken from the caller and the caller's own mandate count,
    ///      and `msg.sender` is also a constructor argument. The address therefore depends only
    ///      on the caller's own inputs: nobody else can deploy to it first, so a transaction
    ///      built against a simulated address (e.g. a USDC approve) cannot be redirected.
    function create(address agent, MandateAccount.Limits calldata limits) external returns (address m) {
        bytes32 salt = keccak256(abi.encode(msg.sender, _byOwner[msg.sender].length));
        m = address(new MandateAccount{salt: salt}(usdc, msg.sender, agent, limits));
        allMandates.push(m);
        _byOwner[msg.sender].push(m);
        _byAgent[agent].push(m);
        isMandate[m] = true;
        emit MandateCreated(msg.sender, agent, m, limits);
    }

    function count() external view returns (uint256) {
        return allMandates.length;
    }

    function mandatesOf(address owner) external view returns (address[] memory) {
        return _byOwner[owner];
    }

    /// @notice Mandates created with `agent` as their first agent. This is a creation-time index:
    ///         anyone can name any agent, and it is not updated by `MandateAccount.setAgent`.
    ///         Treat it as a hint and confirm with `MandateAccount.agent()` and the owner.
    function mandatesRunBy(address agent) external view returns (address[] memory) {
        return _byAgent[agent];
    }
}
