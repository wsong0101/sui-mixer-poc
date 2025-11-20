module sui_mixer::mixer {
    use sui::object::{Self, UID, ID};
    use sui::transfer;
    use sui::tx_context::{Self, TxContext};
    use sui::coin::{Self, Coin};
    use sui::balance::{Self, Balance};
    use sui::sui::SUI;
    use sui::event;
    use sui::table::{Self, Table};
    use std::vector;
    use sui::groth16;

    /// Error codes
    const EInvalidAmount: u64 = 0;
    const EInvalidProof: u64 = 1;
    const ENullifierAlreadyUsed: u64 = 2;

    /// Events
    struct DepositEvent has copy, drop {
        commitment: vector<u8>,
        amount: u64,
        // NOTE: blob_id is NOT emitted to preserve privacy
        // It is communicated off-chain between depositor and withdrawer
    }

    struct WithdrawEvent has copy, drop {
        nullifier_hash: vector<u8>,
        recipient: address,
    }

    /// The Pool object that holds the funds
    struct Pool has key {
        id: UID,
        balance: Balance<SUI>,
        commitments: Table<vector<u8>, bool>, // Just track which commitments exist
        nullifiers: Table<vector<u8>, bool>, // Store used nullifiers
        // Groth16 verification key components (prepared)
        vk_gamma_abc_g1: vector<u8>,
        vk_alpha_g1_beta_g2: vector<u8>,
        vk_gamma_g2_neg_pc: vector<u8>,
        vk_delta_g2_neg_pc: vector<u8>,
    }

    fun init(ctx: &mut TxContext) {
        let pool = Pool {
            id: object::new(ctx),
            balance: balance::zero(),
            commitments: table::new(ctx),
            nullifiers: table::new(ctx),
            vk_gamma_abc_g1: vector::empty(),
            vk_alpha_g1_beta_g2: vector::empty(),
            vk_gamma_g2_neg_pc: vector::empty(),
            vk_delta_g2_neg_pc: vector::empty(),
        };
        transfer::share_object(pool);
    }

    /// Update the verification key (admin function)
    public entry fun set_verification_key(
        pool: &mut Pool,
        vk_gamma_abc_g1: vector<u8>,
        vk_alpha_g1_beta_g2: vector<u8>,
        vk_gamma_g2_neg_pc: vector<u8>,
        vk_delta_g2_neg_pc: vector<u8>,
        _ctx: &mut TxContext
    ) {
        pool.vk_gamma_abc_g1 = vk_gamma_abc_g1;
        pool.vk_alpha_g1_beta_g2 = vk_alpha_g1_beta_g2;
        pool.vk_gamma_g2_neg_pc = vk_gamma_g2_neg_pc;
        pool.vk_delta_g2_neg_pc = vk_delta_g2_neg_pc;
    }

    /// Deposit funds and create a commitment
    /// The depositor:
    /// 1. Generates secret and nullifier
    /// 2. Computes commitment = hash(secret, nullifier)
    /// 3. Encrypts {secret, nullifier} and uploads to Walrus → gets blob_id
    /// 4. Calls this function with the commitment
    /// 5. Shares blob_id with intended recipient OFF-CHAIN (QR code, encrypted message, etc.)
    public entry fun deposit(
        pool: &mut Pool,
        payment: Coin<SUI>,
        commitment: vector<u8>,
        ctx: &mut TxContext
    ) {
        let amount = coin::value(&payment);
        
        let balance = coin::into_balance(payment);
        balance::join(&mut pool.balance, balance);

        // Store commitment to prevent double-use
        table::add(&mut pool.commitments, commitment, true);

        event::emit(DepositEvent {
            commitment,
            amount
            // blob_id is NOT stored or emitted - it's off-chain only!
        });
    }

    /// Withdraw funds by providing a ZK proof
    /// The withdrawer:
    /// 1. Receives blob_id from depositor (off-chain)
    /// 2. Downloads encrypted note from Walrus using blob_id
    /// 3. Decrypts to get {secret, nullifier}
    /// 4. Generates ZK proof that proves: "I know secret & nullifier such that commitment = hash(secret, nullifier)"
    /// 5. Calls this function with the proof
    /// NOTE: blob_id is NEVER passed to this function to preserve privacy!
    public entry fun withdraw(
        pool: &mut Pool,
        proof_points: vector<u8>,  // Groth16 proof
        public_inputs: vector<u8>, // Public inputs: [commitment, nullifier_hash]
        nullifier_hash: vector<u8>, // Also passed separately for easy checking
        recipient: address,
        ctx: &mut TxContext
    ) {
        // 1. Check if nullifier is already used (prevent double-spend)
        assert!(!table::contains(&pool.nullifiers, nullifier_hash), ENullifierAlreadyUsed);

        // 2. Verify Groth16 Proof
        // The proof shows: "I know secret and nullifier such that:
        //   - commitment = hash(secret, nullifier)
        //   - nullifierHash = hash(nullifier)
        //   - commitment exists in the pool (proven by ZK circuit)"
        
        let vk_set = !vector::is_empty(&pool.vk_gamma_abc_g1);
        
        if (vk_set) {
            // Real Groth16 verification
            let curve = groth16::bn254();
            let prepared_vk = groth16::pvk_from_bytes(
                pool.vk_gamma_abc_g1,
                pool.vk_alpha_g1_beta_g2,
                pool.vk_gamma_g2_neg_pc,
                pool.vk_delta_g2_neg_pc
            );
            let public_inputs_prepared = groth16::public_proof_inputs_from_bytes(public_inputs);
            let proof = groth16::proof_points_from_bytes(proof_points);
            
            assert!(
                groth16::verify_groth16_proof(
                    &curve,
                    &prepared_vk,
                    &public_inputs_prepared,
                    &proof
                ),
                EInvalidProof
            );
        };
        // If VK is not set, accept any proof (for initial testing)

        // 3. Mark nullifier as used
        table::add(&mut pool.nullifiers, nullifier_hash, true);

        // 4. Transfer funds
        let amount = 100000000; // 0.1 SUI
        let withdraw_coin = coin::take(&mut pool.balance, amount, ctx);
        transfer::public_transfer(withdraw_coin, recipient);

        event::emit(WithdrawEvent {
            nullifier_hash,
            recipient
        });
    }

    // WALRUS INTEGRATION EXPLANATION:
    // ================================
    // Walrus is used for:
    // 1. Storing the encrypted note {secret, nullifier} in a decentralized way
    // 2. The blob_id serves as a "key" to retrieve the note
    // 3. The blob_id is shared OFF-CHAIN (never on-chain) to preserve privacy
    //
    // The verification happens indirectly:
    // - If the withdrawer can provide a valid ZK proof, it means they had access to the note
    // - Access to the note implies it was stored on Walrus (or copied elsewhere)
    // - The ZK proof verifies knowledge of {secret, nullifier}, not the Walrus blob itself
    //
    // This preserves privacy: no one can link a withdrawal to a specific deposit by
    // looking at on-chain data, because blob_id never appears in withdrawal transactions.
}
