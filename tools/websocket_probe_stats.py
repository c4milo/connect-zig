#!/usr/bin/env python3
"""A probe of the branch claude/websocket-p99-probe alone, not for main. It records counters of
Linux before and after one open loop of tools/websocket_probe.sh, and prints their change.

    tools/websocket_probe_stats.py snap <server pid> <file>
    tools/websocket_probe_stats.py diff <before> <after> <server pid> <load cpus>
"""

import json
import os
import sys


def cpu_rows():
    """Each CPU's user, nice, system, idle, iowait, irq, softirq and steal, in ticks."""
    rows = {}
    with open("/proc/stat") as file:
        for line in file:
            parts = line.split()
            if parts[0].startswith("cpu") and parts[0] != "cpu":
                rows[parts[0][3:]] = [int(value) for value in parts[1:9]]
    return rows


def processes():
    """Each process's name, its user and system ticks, and the CPU it last ran on."""
    found = {}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/stat") as file:
                text = file.read()
        except OSError:
            continue
        name = text[text.index("(") + 1 : text.rindex(")")]
        fields = text[text.rindex(")") + 2 :].split()
        found[pid] = [name, int(fields[11]) + int(fields[12]), int(fields[36])]
    return found


def server(pid):
    """The server's threads' time on a CPU and time on the run queue in ns, and its switches."""
    totals = {"run_ns": 0, "wait_ns": 0, "voluntary": 0, "involuntary": 0}
    for task in os.listdir(f"/proc/{pid}/task"):
        with open(f"/proc/{pid}/task/{task}/schedstat") as file:
            run, wait, _ = file.read().split()
        totals["run_ns"] += int(run)
        totals["wait_ns"] += int(wait)
        with open(f"/proc/{pid}/task/{task}/status") as file:
            for line in file:
                if line.startswith("voluntary_ctxt_switches"):
                    totals["voluntary"] += int(line.split(":")[1])
                elif line.startswith("nonvoluntary_ctxt_switches"):
                    totals["involuntary"] += int(line.split(":")[1])
    return totals


def snap(pid, path):
    with open(path, "w") as file:
        json.dump({"cpus": cpu_rows(), "processes": processes(), "server": server(pid)}, file)


def diff(before_path, after_path, pid, load_cpus):
    with open(before_path) as file:
        before = json.load(file)
    with open(after_path) as file:
        after = json.load(file)
    cells = []
    for cpu, now in after["cpus"].items():
        then = before["cpus"].get(cpu)
        if then is None:
            continue
        change = [b - a for a, b in zip(then, now)]
        total = sum(change) or 1
        busy = total - change[3] - change[4]
        cells.append(f"cpu{cpu} {busy * 100 // total}%/st{change[7] * 100 / total:.1f}/si{change[6] * 100 // total}")
    server_now, server_then = after["server"], before["server"]
    server_cell = (
        f"run {(server_now['run_ns'] - server_then['run_ns']) / 1e6:.0f} ms, "
        f"queue {(server_now['wait_ns'] - server_then['wait_ns']) / 1e6:.1f} ms, "
        f"inv {server_now['involuntary'] - server_then['involuntary']}"
    )
    others = []
    for process, (name, ticks, cpu) in after["processes"].items():
        if process == pid or name == "load":
            continue
        then = before["processes"].get(process)
        spent = ticks - (then[1] if then else 0)
        if spent > 0:
            others.append((spent, f"{name}@{cpu} {spent * 10} ms"))
    others.sort(reverse=True)
    top = "; ".join(cell for _, cell in others[:4]) or "none"
    print(f"{server_cell} | {' '.join(cells)} | {top}")


def main():
    if sys.argv[1] == "snap":
        snap(sys.argv[2], sys.argv[3])
    else:
        diff(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5])


if __name__ == "__main__":
    main()
