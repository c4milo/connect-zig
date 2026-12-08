# shellcheck shell=sh
# tools/transcoding_bench_check.sh sets the variables this file reads, which shellcheck cannot see
# when it reads this file alone.
# shellcheck disable=SC2154
# The servers of tools/transcoding_bench_check.sh (decision 58), which sources this file: how each
# one starts on its core, how the script waits for it, and what /proc says of it. It reads what the
# script sets: work, the programs, the ports and the pins.

# The tenths of a second a server may take to start: .NET and Envoy take the longest.
start_tries=300

# Envoy's grpc_json_transcoder over the schema's descriptors, which sends each call over gRPC to
# the upstream, in cleartext h2. It prints proto3 JSON as the other servers do: no field at its
# default value, and each enum by its name.
cat >"${work}/envoy.yaml" <<YAML
static_resources:
  listeners:
    - name: transcoding
      address:
        socket_address: { address: 127.0.0.1, port_value: ${envoy_port} }
      filter_chains:
        - filters:
            - name: envoy.filters.network.http_connection_manager
              typed_config:
                "@type": type.googleapis.com/envoy.extensions.filters.network.http_connection_manager.v3.HttpConnectionManager
                stat_prefix: transcoding
                codec_type: HTTP1
                route_config:
                  virtual_hosts:
                    - name: library
                      domains: ["*"]
                      routes:
                        - match: { prefix: "/" }
                          route: { cluster: upstream, timeout: 60s }
                http_filters:
                  - name: envoy.filters.http.grpc_json_transcoder
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.grpc_json_transcoder.v3.GrpcJsonTranscoder
                      proto_descriptor: ${work}/library.binpb
                      services: [library.v1.LibraryService]
                      convert_grpc_status: true
                      print_options:
                        add_whitespace: false
                        always_print_primitive_fields: false
                        always_print_enums_as_ints: false
                        preserve_proto_field_names: false
                  - name: envoy.filters.http.router
                    typed_config:
                      "@type": type.googleapis.com/envoy.extensions.filters.http.router.v3.Router
  clusters:
    - name: upstream
      type: STATIC
      typed_extension_protocol_options:
        envoy.extensions.upstreams.http.v3.HttpProtocolOptions:
          "@type": type.googleapis.com/envoy.extensions.upstreams.http.v3.HttpProtocolOptions
          explicit_http_config:
            http2_protocol_options: {}
      load_assignment:
        cluster_name: upstream
        endpoints:
          - lb_endpoints:
              - endpoint:
                  address:
                    socket_address: { address: 127.0.0.1, port_value: ${upstream_port} }
YAML

# The port each server listens on.
port_of() {
    case "$1" in
        connect-zig) echo "${zig_port}" ;;
        vanguard-go) echo "${vanguard_port}" ;;
        grpc-gateway) echo "${gateway_port}" ;;
        aspnet) echo "${aspnet_port}" ;;
        envoy) echo "${envoy_port}" ;;
        rest_over_grpc) echo "${rust_port}" ;;
    esac
}

# Waits until a server on port $1 answers HTTP, or its process $2 ends.
wait_ready() {
    for _ in $(seq 1 "${start_tries}"); do
        curl -s -o /dev/null "http://127.0.0.1:$1/" && return 0
        kill -0 "$2" 2>/dev/null || return 1
        sleep 0.1
    done
    return 1
}

# Starts a server on its core, and sets server_pid, and upstream_pid for Envoy.
start() {
    log="${work}/$1.log"
    upstream_pid=""
    case "$1" in
        connect-zig)
            ${server_pin} "${zig_server}" "${zig_port}" >"${log}" 2>&1 &
            ;;
        vanguard-go)
            GOMAXPROCS=1 ${server_pin} "${go_server}" vanguard "${vanguard_port}" >"${log}" 2>&1 &
            ;;
        grpc-gateway)
            GOMAXPROCS=1 ${server_pin} "${go_server}" gateway "${gateway_port}" >"${log}" 2>&1 &
            ;;
        aspnet)
            DOTNET_PROCESSOR_COUNT=1 ${server_pin} "${dotnet}" "${aspnet_dll}" "${aspnet_port}" >"${log}" 2>&1 &
            ;;
        envoy)
            # One P: with six, the upstream's goroutines woke each other on other CPUs, and each
            # call waited 2 ms in it while Envoy's core was 60% busy (decision 58 as amended).
            GOMAXPROCS=1 ${upstream_pin} "${go_server}" upstream "${upstream_port}" \
                >"${work}/upstream.log" 2>&1 &
            upstream_pid=$!
            wait_ready "${upstream_port}" "${upstream_pid}" || {
                echo "transcoding_bench: the upstream did not start" >&2
                cat "${work}/upstream.log" >&2
                return 1
            }
            ${server_pin} "${envoy}" -c "${work}/envoy.yaml" --concurrency 1 --log-level warn \
                --disable-hot-restart --use-dynamic-base-id >"${log}" 2>&1 &
            ;;
        rest_over_grpc)
            # One thread by construction: tokio's current-thread runtime.
            ${server_pin} "${rust_server}" "${rust_port}" >"${log}" 2>&1 &
            ;;
    esac
    server_pid=$!
    wait_ready "$(port_of "$1")" "${server_pid}" || {
        echo "transcoding_bench: $1 did not start" >&2
        cat "${log}" >&2
        return 1
    }
}

stop() {
    for pid in ${server_pid} ${upstream_pid}; do
        kill "${pid}" 2>/dev/null || true
        wait "${pid}" 2>/dev/null || true
    done
    server_pid=""
    upstream_pid=""
}

# The CPU ticks a process has run, its threads included: utime and stime (proc(5)). The name in
# the second field holds no space for these programs.
cpu_ticks() {
    awk '{ print $14 + $15 }' "/proc/$1/stat"
}

# The user and the system ticks a process has run, its threads included: utime and stime
# (proc(5)).
cpu_split() {
    awk '{ print $14, $15 }' "/proc/$1/stat"
}

# The peak resident memory of a process in KiB (proc(5), VmHWM).
peak_kb() {
    awk '/^VmHWM:/ { print $2 }' "/proc/$1/status"
}

# The busy and the total ticks of the CPUs of a list such as 2,3, from /proc/stat (proc(5)): busy
# counts user, nice, system, irq, softirq and steal.
cpu_busy() {
    awk -v cpus=",$1," '
        $1 ~ /^cpu[0-9]+$/ && index(cpus, "," substr($1, 4) ",") {
            busy += $2 + $3 + $4 + $7 + $8 + $9
            total += $2 + $3 + $4 + $5 + $6 + $7 + $8 + $9
        }
        END { print busy + 0, total + 0 }' /proc/stat
}
