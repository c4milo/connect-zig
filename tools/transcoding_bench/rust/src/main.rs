//! The server of tools/transcoding_bench_check.sh in Rust (decision 58), over the library of
//! library.rs:
//!
//!     transcoding-bench-rust <port>
//!
//! rest_over_grpc transcodes each call to the tonic service through the bridge that it writes at
//! build time, and hyper serves HTTP/1.1 in cleartext on one thread of tokio. It listens on
//! 127.0.0.1:<port>, and prints "listening on port <port>".

mod library;

use std::error::Error;
use std::process::ExitCode;
use std::sync::Arc;

use hyper::server::conn::http1;
use hyper_util::rt::TokioIo;
use hyper_util::service::TowerToHyperService;
use rest_over_grpc::serving::RestService;
use tokio::net::TcpListener;

/// The transcoder that build.rs writes, which names the schema's package as `library::v1`.
mod transcoder {
    #![allow(clippy::all, reason = "code that rest_over_grpc writes")]
    use super::library;
    include!(concat!(env!("OUT_DIR"), "/transcoder.rest.rs"));
}

/// The largest body that the server reads, as the crate's examples take it: the calls' bodies
/// hold less than 100 bytes.
const BODY_BYTES_MAX: usize = 64 * 1024;

fn main() -> ExitCode {
    let Some(port) = std::env::args()
        .nth(1)
        .and_then(|text| text.parse::<u16>().ok())
    else {
        eprintln!("usage: transcoding-bench-rust <port>");
        return ExitCode::from(2);
    };
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .build()
    {
        Ok(runtime) => runtime,
        Err(error) => {
            eprintln!("transcoding-bench-rust: {error}");
            return ExitCode::FAILURE;
        }
    };
    match runtime.block_on(serve(port)) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("transcoding-bench-rust: {error}");
            ExitCode::FAILURE
        }
    }
}

async fn serve(port: u16) -> Result<(), Box<dyn Error>> {
    let listener = TcpListener::bind(("127.0.0.1", port)).await?;
    println!("listening on port {}", listener.local_addr()?.port());
    // No guard: no other server of the benchmark checks a caller.
    let bridge =
        library::v1::__rest_over_grpc_bridge_LibraryService::LibraryServiceRestBridge::externally_authenticated(
            library::Library::new(),
        );
    // Each connection shares the one transcoder, and its library.
    let service = RestService::new(Arc::new(transcoder::Transcoder::new(bridge)))
        .with_max_body_bytes(BODY_BYTES_MAX);
    loop {
        let (stream, _) = listener.accept().await?;
        // As Go's net/http and Kestrel do by default, and colibri does.
        stream.set_nodelay(true)?;
        let connection = TowerToHyperService::new(service.clone());
        tokio::spawn(async move {
            // A connection that the load closes ends here; the server goes on.
            let _ = http1::Builder::new()
                .serve_connection(TokioIo::new(stream), connection)
                .await;
        });
    }
}
