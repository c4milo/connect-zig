#!/usr/bin/env python3
"""Chooses the CPUs of tools/transcoding_bench_check.sh: tools/fullstack/placement.py's server and load,
and the CPUs of Envoy's upstream.

    tools/transcoding_bench/transcoding_bench_placement.py [sysfs root]

It prints one line: the server's CPU, the load's CPUs, and the threads of one core, as
tools/fullstack/placement.py does, then the upstream's CPUs joined by commas. The upstream takes
each CPU online that neither the server's core nor the load holds, and not CPU 0, which runs the
scripts. Where none is left, as on a machine of 4 CPUs, it takes CPU 0: the report then says that
the upstream shared a CPU. With fewer than 4 CPUs it prints `- - <threads> -`.
"""

import os
import pathlib
import sys

sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "fullstack"))

import placement


def upstream(online, line, siblings_of):
    """The upstream's CPUs, from the CPUs online, fullstack's line, and a function that gives the
    threads of a CPU's core."""
    server, load, _ = line.split()
    if server == "-":
        return "-"
    taken = {0, *siblings_of(int(server)), *(int(cpu) for cpu in load.split(","))}
    left = [cpu for cpu in online if cpu not in taken]
    return ",".join(map(str, left)) if left else "0"


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "/sys/devices/system/cpu"
    online = placement.cpus_of(placement.read(root, "online"))
    core0 = placement.cpus_of(placement.read(root, "cpu0/topology/thread_siblings_list"))
    line = placement.placement(online, core0)

    def siblings_of(cpu):
        return placement.cpus_of(placement.read(root, os.path.join(f"cpu{cpu}", "topology/thread_siblings_list")))

    print(f"{line} {upstream(online, line, siblings_of)}")


if __name__ == "__main__":
    main()
