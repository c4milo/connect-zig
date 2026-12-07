//! Writes the code of examples/transcoding's schema from the descriptor set that
//! tools/transcoding_bench_check.sh writes with `buf build`, which LIBRARY_DESCRIPTORS names:
//! tonic's messages and server trait, pbjson's proto3 JSON, and rest_over_grpc's routes, its
//! transcoder, and its bridge to the tonic service.

use std::env;
use std::error::Error;
use std::fs;

use prost::Message;

fn main() -> Result<(), Box<dyn Error>> {
    println!("cargo:rerun-if-env-changed=LIBRARY_DESCRIPTORS");
    let path = env::var("LIBRARY_DESCRIPTORS")
        .map_err(|_| "LIBRARY_DESCRIPTORS names no descriptor set")?;
    println!("cargo:rerun-if-changed={path}");
    let encoded = fs::read(&path)?;
    let descriptors = prost_types::FileDescriptorSet::decode(encoded.as_slice())?;
    tonic_prost_build::configure()
        .build_client(false)
        .build_server(true)
        .build_transport(false)
        .compile_fds(descriptors)?;
    pbjson_build::Builder::new()
        .register_descriptors(&encoded)?
        .build(&[".library"])?;
    rest_over_grpc::build::compile_fds(&encoded, env::var("OUT_DIR")?)?;
    Ok(())
}
