"""The rules of the method of tools/transcoding_bench_check.sh (decision 58 as amended), which
tools/transcoding_bench/transcoding_bench_report.py applies to each result. A result that breaks one is not a
measure of the server alone, and the report says why under its tables.

- At its peak, a server's core runs at least 90% of each second. Below that, something other than
  the server set the peak: Envoy's upstream, with six Ps, kept Envoy's core 60% busy.
- The calls of the two halves of a peak's round differ by 10% or less. More, and the server was
  not in its steady state: ASP.NET Core's rate rose four times as .NET's JIT compiled its code
  again.
- The rate a server held is 1.05 times its peak or less. More, and the peak missed the server's
  fastest state.
"""

# The least share of each second that a server's core runs at its peak.
busy_floor = 0.9
# The most that the calls of a round's two halves may differ, as a share of the greater half.
steady_share = 0.1
# The most that a rate held may pass the median peak, as a multiple of it.
held_ceiling = 1.05


def busy(peak, ticks, seconds):
    """The share of each second of the round that the server's core ran."""
    return peak["ticks"] / ticks / seconds


def change(peak):
    """How much the calls of the round's two halves differ, as a share of the greater, or None
    when the results give no halves."""
    halves = peak.get("halves")
    if not halves or max(halves) == 0:
        return None
    return abs(halves[1] - halves[0]) / max(halves)


def peak_flags(peak, ticks, seconds):
    """What a peak breaks: a text for each rule."""
    texts = []
    share = busy(peak, ticks, seconds)
    if share < busy_floor:
        texts.append(f"round {peak['round']}: its core ran {share:.0%} of the peak, so something else set the peak")
    moved = change(peak)
    if moved is not None and moved > steady_share:
        texts.append(
            f"round {peak['round']}: its calls changed by {moved:.0%} between the halves of the peak, "
            "so it was not in its steady state"
        )
    return texts


def flags(peaks, held_rate, median_rate, ticks, seconds):
    """What the peaks of a server and a call, and its median rate held, break: a text for each
    rule, in the order of the rounds."""
    texts = []
    for peak in sorted(peaks, key=lambda each: each["round"]):
        texts += peak_flags(peak, ticks, seconds)
    if held_rate is not None and median_rate and held_rate > median_rate * held_ceiling:
        texts.append(
            f"it held {held_rate:,.0f} a second, above its peak of {median_rate:,.0f}, "
            "so the peak missed its fastest state"
        )
    return texts
