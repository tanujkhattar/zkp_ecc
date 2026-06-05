#!/bin/bash

# Get the repository root directory relative to the script location
REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)

# Initialize variables with defaults
PROVING_MODE="cpu"
NUM_REPETITIONS="1"
NUM_SHOTS="64"
KMX=""
ELF="$REPO_ROOT/docs/example_data/iadd64_fuzzer.elf"
QUBIT_COUNTS=""
TOFFOLI_COUNTS=""
TOTAL_OPS=""
ADDER_BIT_WIDTH="64"

# Parse command line arguments
while [[ "$#" -gt 0 ]]; do
    case $1 in
        --proving-mode) PROVING_MODE="$2"; shift ;;
        --num-repetitions) NUM_REPETITIONS="$2"; shift ;;
        --num-shots) NUM_SHOTS="$2"; shift ;;
        --kmx) KMX="$2"; shift ;;
        --elf) ELF="$2"; shift ;;
        --qubit-counts) QUBIT_COUNTS="$2"; shift ;;
        --toffoli-counts) TOFFOLI_COUNTS="$2"; shift ;;
        --total-ops) TOTAL_OPS="$2"; shift ;;
        --adder-bit-width) ADDER_BIT_WIDTH="$2"; shift ;;
        -h|--help)
            echo "Usage: $0 [OPTIONS]"
            echo "Options:"
            echo "  --proving-mode <mode>      'cpu', 'single-gpu', or 'multi-gpu' (Default: cpu)"
            echo "  --num-repetitions <string> Space-separated list of repetitions (e.g. \"1 10 50\")"
            echo "  --num-shots <string>       Space-separated list of shots (e.g. \"64 128 256\")"
            echo "  --kmx <path>               Path to .kmx file (Required)"
            echo "  --elf <path>               Path to compiled fuzzer ELF (Default: docs/example_data/iadd64_fuzzer.elf)"
            echo "  --qubit-counts <int>       Max qubit count demand (Required)"
            echo "  --toffoli-counts <int>     Max non-Clifford count demand for 1 repetition (Required)"
            echo "  --total-ops <int>          Max circuit instructions demand for 1 repetition (Required)"
            echo "  --adder-bit-width <int>    Bit width of the adder (Default: 64)"
            exit 0
            ;;
        *) echo "Unknown parameter passed: $1"; exit 1 ;;
    esac
    shift
done

# Check if required arguments are provided
if [ -z "$KMX" ] || [ -z "$QUBIT_COUNTS" ] || [ -z "$TOFFOLI_COUNTS" ] || [ -z "$TOTAL_OPS" ]; then
    echo "Error: Missing required arguments."
    echo "Run '$0 --help' for usage info."
    exit 1
fi

# Resolve relative paths to absolute paths if they exist
[ -f "$KMX" ] && KMX=$(realpath "$KMX")
[ -f "$ELF" ] && ELF=$(realpath "$ELF")

echo "Starting generalized ZK Proof generation and verification loop..."
echo "Proving Mode: $PROVING_MODE"
echo "Repetitions: $NUM_REPETITIONS"
echo "Shots: $NUM_SHOTS"
echo "Circuit: $KMX"
echo "Fuzzer ELF: $ELF"

# Configure environment based on proving mode
case "$PROVING_MODE" in
    cpu)
        echo "Configuring for CPU proving (AVX2 enabled)..."
        PROVER_RUSTFLAGS="-C target-cpu=native -C target-feature=+avx2"
        unset SP1_PROVER
        unset USE_CLUSTER
        unset SP1_DOCKER
        ;;
    single-gpu)
        echo "Configuring for Single-GPU proving (CUDA)..."
        export SP1_DOCKER=true
        export SP1_PROVE_TIMEOUT_HOURS=240
        export SP1_PROVER=cuda
        export RUST_LOG=info
        unset USE_CLUSTER
        PROVER_RUSTFLAGS=""
        ;;
    multi-gpu)
        echo "Configuring for Multi-GPU proving (SP1 Cluster)..."
        export SP1_DOCKER=true
        export SP1_PROVE_TIMEOUT_HOURS=240
        export USE_CLUSTER=true
        export CLI_CLUSTER_RPC=${CLI_CLUSTER_RPC:-http://127.0.0.1:50051}
        export CLI_REDIS_NODES=${CLI_REDIS_NODES:-redis://:redispassword@127.0.0.1:6379/0}
        export RUST_LOG=info
        unset SP1_PROVER
        PROVER_RUSTFLAGS=""
        ;;
    *)
        echo "Error: Unknown proving mode '$PROVING_MODE'. Use 'cpu', 'single-gpu', or 'multi-gpu'."
        exit 1
        ;;
esac

KMX_BASENAME=$(basename -- "$KMX")
FNAME="${KMX_BASENAME%.*}"

# Ensure proofs directory exists
mkdir -p "$REPO_ROOT/proofs/$FNAME"

cd "$REPO_ROOT"

for nrep in $NUM_REPETITIONS; do
    # Calculate scaled demands for the current repetition count
    SCALED_TOFFOLI=$((TOFFOLI_COUNTS * nrep))
    SCALED_TOTAL_OPS=$((TOTAL_OPS * nrep))

    for nshots in $NUM_SHOTS; do
        echo "=========================================================================="
        echo "Running Proof for reps: $nrep, shots: $nshots in $PROVING_MODE mode"
        echo "=========================================================================="

        PROOF_PATH="$REPO_ROOT/proofs/$FNAME/proof_${nrep}_${nshots}.bin"
        VKEY_PATH="$REPO_ROOT/proofs/$FNAME/vkey_${nrep}_${nshots}.bin"

        # Run Prover (this will also verify and log benchmarks)
        # Apply RUSTFLAGS only to the prover for local AVX acceleration in CPU mode
        RUSTFLAGS="$PROVER_RUSTFLAGS" cargo run --release -p example_zkp_prove -- \
            --example-zkp-fuzzer-machine-code-path "$ELF" \
            --circuit-path "$KMX" \
            --demanded-max-qubit-count "$QUBIT_COUNTS" \
            --demanded-max-non-clifford-count "$SCALED_TOFFOLI" \
            --demanded-max-circuit-instructions "$SCALED_TOTAL_OPS" \
            --demanded-num-samples "$nshots" \
            --adder-bit-width "$ADDER_BIT_WIDTH" \
            --num-repetitions "$nrep" \
            --proof-out-path "$PROOF_PATH" \
            --vkey-out-path "$VKEY_PATH"

        if [ $? -ne 0 ]; then
            echo "Prover failed for reps: $nrep, shots: $nshots"
            exit 1
        fi

        # Run Verifier (as a secondary check)
        # Run with same RUSTFLAGS as prover to avoid recompiling shared dependencies
        RUSTFLAGS="$PROVER_RUSTFLAGS" cargo run --release -p example_zkp_verify -- \
            --demanded-max-qubit-count "$QUBIT_COUNTS" \
            --demanded-max-non-clifford-count "$SCALED_TOFFOLI" \
            --demanded-max-circuit-instructions "$SCALED_TOTAL_OPS" \
            --demanded-num-samples "$nshots" \
            --demanded-adder-bit-width "$ADDER_BIT_WIDTH" \
            --demanded-num-repetitions "$nrep" \
            --proof-path "$PROOF_PATH" \
            --example-zkp-fuzzer-machine-code-path "$ELF"

        if [ $? -ne 0 ]; then
            echo "Verifier failed for reps: $nrep, shots: $nshots"
            exit 1
        fi
    done
done

echo "Completed all proofs successfully."
