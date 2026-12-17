#!/usr/bin/env bash
# Print this task's rank, host, allowed CPUs, and the NUMA nodes of those
# CPUs. job.sh launches it with the same options as the benchmark step it
# precedes, so the output shows the binding that step gets.
rank=${SLURM_PROCID:-${PMI_RANK:-${PMIX_RANK:-${OMPI_COMM_WORLD_RANK:-?}}}}
cpus=$(awk '/^Cpus_allowed_list:/ { print $2 }' /proc/self/status)
mems=$(awk '/^Mems_allowed_list:/ { print $2 }' /proc/self/status)
numa=
IFS=, read -r -a ranges <<< "$cpus"
for r in "${ranges[@]}"; do
    lo=${r%-*} hi=${r#*-}
    for ((c = lo; c <= hi; c++)); do
        for d in /sys/devices/system/cpu/cpu$c/node*; do
            [[ -e $d ]] || continue
            n=${d##*/node}
            [[ ,$numa, == *,$n,* ]] || numa+=${numa:+,}$n
        done
    done
done
printf 'rank=%s host=%s cpus=%s numa=%s mems_allowed=%s\n' "$rank" "$(hostname)" "$cpus" "${numa:-unknown}" "$mems"
