pragma circom 2.0.0;

// Simplified ZK circuit for withdraw proof
// Proves: "I know secret and nullifier such that commitment = hash(secret, nullifier)"
// Public inputs: commitment, nullifierHash
// Private inputs: secret, nullifier

template Withdraw() {
    // Private inputs
    signal input secret;
    signal input nullifier;
    
    // Public inputs (what the verifier knows)
    signal input commitment;
    signal input nullifierHash;
    
    // Intermediate signals
    signal secretSquared;
    signal nullifierSquared;
    signal computedCommitment;
    signal computedNullifierHash;
    
    // Compute commitment from secret and nullifier
    secretSquared <== secret * secret;
    nullifierSquared <== nullifier * nullifier;
    computedCommitment <== secretSquared + nullifierSquared;
    
    // Compute nullifier hash
    computedNullifierHash <== nullifierSquared;
    
    // Constraint: computed commitment must equal the public commitment
    commitment === computedCommitment;
    
    // Constraint: computed nullifier hash must equal the public nullifier hash
    nullifierHash === computedNullifierHash;
}

component main {public [commitment, nullifierHash]} = Withdraw();
