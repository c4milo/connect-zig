# shellcheck shell=sh
# The order of each round of tools/transcoding_bench_check.sh (decision 58 as amended), which
# sources this file.

# The words of $2 in the order of round $1, which counts from 1: turned by one each round. The
# servers turn, so that a drift of the machine does not fall on one server alone. The calls turn,
# so that no call is always the first that a server serves.
of_round() {
    echo "$2" | awk -v turn="$(($1 - 1))" '{
        for (i = 1; i <= NF; i++) printf "%s%s", $((i - 1 + turn) % NF + 1), (i < NF ? " " : "\n")
    }'
}
