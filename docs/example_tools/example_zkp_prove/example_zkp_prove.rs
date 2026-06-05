use clap::Parser;
use sp1_sdk::{Elf, ProveRequest, Prover, ProverClient, ProvingKey, SP1Stdin};
use std::fs;
use std::fs::OpenOptions;
use std::io::Write;
use std::sync::Arc;
use std::time::{Duration, Instant};

use sp1_cluster_utils::{request_proof_from_env, ClusterElf};
use sp1_sdk::network::proto::types::ProofMode;

#[derive(Parser, Debug)]
struct CommandLineArgs {
    #[arg(long)]
    circuit_path: String,
    #[arg(long)]
    example_zkp_fuzzer_machine_code_path: String,
    #[arg(long)]
    proof_out_path: String,
    #[arg(long)]
    vkey_out_path: Option<String>,
    #[arg(long)]
    demanded_max_qubit_count: u64,
    #[arg(long)]
    demanded_max_non_clifford_count: u64,
    #[arg(long)]
    demanded_max_circuit_instructions: u64,
    #[arg(long)]
    demanded_num_samples: u64,
    #[arg(long, default_value_t = 64)]
    adder_bit_width: u64,
    #[arg(long, default_value_t = 1)]
    num_repetitions: u64,
}

/// Helper function to format Duration into a human-readable HH:MM:SS.ms string
fn format_duration(duration: Duration) -> String {
    let secs = duration.as_secs();
    let ms = duration.subsec_millis();
    let hours = secs / 3600;
    let mins = (secs % 3600) / 60;
    let secs = secs % 60;

    if hours > 0 {
        format!("{:02}h {:02}m {:02}s {}ms", hours, mins, secs, ms)
    } else if mins > 0 {
        format!("{:02}m {:02}s {}ms", mins, secs, ms)
    } else {
        format!("{}.{:03}s", secs, ms)
    }
}

#[tokio::main]
async fn main() {
    let args = CommandLineArgs::parse();

    // Serialize values to be read by the ZKP machine.
    let mut stdin = SP1Stdin::new();
    stdin.write(&args.demanded_max_qubit_count);
    stdin.write(&args.demanded_max_non_clifford_count);
    stdin.write(&args.demanded_max_circuit_instructions);
    stdin.write(&args.demanded_num_samples);
    stdin.write(&args.adder_bit_width);
    stdin.write(&args.num_repetitions);
    let circuit_bytes = std::fs::read(&args.circuit_path)
        .unwrap_or_else(|_| panic!("Failed to read circuit from {}", args.circuit_path));
    stdin.write_vec(circuit_bytes);

    // Read the elf file defining the ZKP machine.
    let client = ProverClient::from_env().await;
    let machine_code = fs::read(args.example_zkp_fuzzer_machine_code_path)
        .expect("Failed to read machine code input.");
    let machine_elf: Elf = Elf::Dynamic(Arc::from(machine_code.clone().into_boxed_slice()));
    let machine = client.setup(machine_elf).await.expect("failed to setup");

    let start_time = Instant::now();

    // Compute the proof.
    let prove_start_time = Instant::now();
    let use_cluster = std::env::var("USE_CLUSTER").unwrap_or_default() == "true";
    let proof = if use_cluster {
        println!("Proving mode enabled: Submitting STARK Proof to remote SP1 Cluster...");
        let cluster_elf = ClusterElf::NewElf(machine_code.clone());
        let timeout_hours: u64 = std::env::var("SP1_PROVE_TIMEOUT_HOURS")
            .unwrap_or_else(|_| "4".to_string())
            .parse()
            .expect("SP1_PROVE_TIMEOUT_HOURS must be a valid integer");
        println!("PARSED TIMEOUT HOURS: {}", timeout_hours);

        let results = request_proof_from_env(
            ProofMode::Compressed,
            timeout_hours,
            cluster_elf,
            stdin.clone(),
        )
        .await
        .expect("Failed to get proof from cluster");

        println!(
            "Successfully received proof from cluster! Proof ID: {}",
            results.proof_id
        );
        let p: sp1_sdk::SP1ProofWithPublicValues = results.proof.into();
        p
    } else {
        println!("Proving mode enabled: Generating cryptographic STARK Proof locally...");
        client
            .prove(&machine, stdin)
            .compressed()
            .await
            .expect("failed to generate proof")
    };
    let prove_elapsed = prove_start_time.elapsed();
    println!(
        "Successfully generated proof in {}",
        format_duration(prove_elapsed)
    );

    // Save the proof.
    proof
        .save(&args.proof_out_path)
        .expect("failed to save proof");
    println!("Wrote proof to {}", &args.proof_out_path);

    // Optionally save the verifying key for the machine.
    if let Some(path) = args.vkey_out_path {
        let vk = machine.verifying_key();
        let vk_bytes = bincode::serialize(vk).expect("failed to serialize verifying key");
        let mut file = std::fs::File::create(&path).expect("failed to create vkey file");
        file.write_all(&vk_bytes)
            .expect("failed to write vkey to file");
        println!("Wrote vkey to {}", &path);
    }

    // Verify the proof.
    let verify_start_time = Instant::now();
    client
        .verify(&proof, machine.verifying_key(), None)
        .expect("failed to verify proof");
    let verify_elapsed = verify_start_time.elapsed();
    let verify_elapsed_str = format_duration(verify_elapsed);
    println!("Successfully verified proof in {}", verify_elapsed_str);

    let total_elapsed = start_time.elapsed();

    // Log performance metrics.
    let circuit_path = std::path::Path::new(&args.circuit_path);
    let circuit_dir = circuit_path.parent().unwrap_or(std::path::Path::new("."));
    let circuit_name = circuit_path.file_stem().unwrap().to_str().unwrap();
    let stats_file_path = circuit_dir.join(format!("{}_benchmark.log", circuit_name));

    let mut file = OpenOptions::new()
        .create(true)
        .append(true)
        .open(&stats_file_path)
        .expect("Failed to open performance log");

    writeln!(
        file,
        "[{}] PROVE TESTS {} (reps {}): Generated in {}, Verified in {}, Total session time: {}",
        chrono::Local::now().to_rfc3339(),
        args.demanded_num_samples,
        args.num_repetitions,
        format_duration(prove_elapsed),
        verify_elapsed_str,
        format_duration(total_elapsed)
    )
    .unwrap();
    println!(
        "Performance metrics logged to: {}",
        stats_file_path.display()
    );
}
