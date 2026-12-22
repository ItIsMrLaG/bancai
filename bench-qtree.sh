#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
ulimit -s unlimited

deps=$(realpath "${DEPS:-..}")   # Parent directory of QTreeBancai
with_inpla=${WITH_INPLA:-0}
block=${BLOCK_SIZE:-64}
pause=${PAUSE:-1}
read -ra threads <<< "${THREADS:-1 2 4 6 8 12 14 16 20 22}"
if (( $# == 0 )); then set -- G57 bcspwr10; fi

[[ ${threads[0]} == 1 ]] || { echo "Start THREADS with 1"; exit 1; }
[[ $block == 32 || $block == 64 ]] || { echo "BLOCK_SIZE must be 32 or 64"; exit 1; }
[[ $with_inpla == 0 || $with_inpla == 1 ]] || { echo "WITH_INPLA must be 0 or 1"; exit 1; }
if [[ $with_inpla == 1 ]]; then
    [[ -x "$deps/inpla/inpla" ]] || { echo "Build $deps/inpla/inpla first"; exit 1; }
    grep -aq 'eval_ns=' "$deps/inpla/inpla" || { echo "Rebuild Inpla with inpla-timing.patch"; exit 1; }
fi
python3 -c 'import matplotlib'
results=${RESULTS_DIR:-"$PWD/qtree-results"}
mkdir -p "$results"
out=$(mktemp -d "$(realpath "$results")/$(date +%Y%m%d-%H%M%S)-ws$block-XXXX")
echo "Results in $out"

if [[ -n ${BANCAI_BIN_DIR:-} ]]; then
    bancai="$BANCAI_BIN_DIR/bancai-$block"
else
    zig build --prefix "$out/build" -Doptimize=ReleaseFast -Dtime-eval=true \
        -Dfetcher=work_stealing -Dmulti_heap=work_stealing -Dblock_size="$block"
    bancai="$out/build/bin/bancai"
fi
[[ -x "$bancai" ]] || { echo "Missing executable: $bancai"; exit 1; }

mkdir "$out/bancai" "$out/bancai/inputs" "$out/logs"
if [[ $with_inpla == 1 ]]; then
    mkdir "$out/inpla"
    cp -R "$deps/QTreeInpla/src" "$out/inpla/"
fi
cp -R "$deps/QTreeBancai/src" "$out/bancai/"
echo "graph,engine,threads,run,block_size,bfs_s,total_s,status,attempts,exit_code" > "$out/raw.csv"

for graph in "$@"; do
    # Print the vector after timing, so every run can be checked.
    if [[ $graph == smoke ]]; then
        cp "$deps/QTreeBancai/test/bfs_tests.in" "$out/bancai/inputs/$graph.in"
        heap=65536
    else
        src="experiments_bfs/$graph.in"
        sed '/^r;$/d' "$deps/QTreeBancai/$src" > "$out/bancai/inputs/$graph.in"
        echo 'r;' >> "$out/bancai/inputs/$graph.in"
        heap=4194304
        if [[ $graph == bcspwr10 ]]; then heap=33554432; fi
    fi

    if [[ $with_inpla == 1 ]]; then
        if [[ $graph == smoke ]]; then
            cp "$deps/QTreeInpla/test/bfs_tests.in" "$out/inpla/$graph.in"
            echo 'exit;' >> "$out/inpla/$graph.in"
            xms=16
        else
            sed 's/^exit;$/r; exit;/' "$deps/QTreeInpla/$src" > "$out/inpla/$graph.in"
            cmp <(grep '^coo ~' "$out/inpla/$graph.in") <(grep '^coo ~' "$out/bancai/inputs/$graph.in")
            xms=22
        fi
    fi

    if [[ -n ${RESUME_FROM:-} ]]; then
        python3 qtree_results.py "$out" --resume "$results/$RESUME_FROM" "$graph" "$block" "${threads[@]}"
    fi

    for run in {1..10}; do
        for t in "${threads[@]}"; do
            log="$out/logs/$graph-$t-$run"
            # Skip measurements already imported from raw.csv.
            if [[ -f "$log-Bancai.log" ]]; then continue; fi

            inpla_stats=()
            if [[ $with_inpla == 1 ]]; then
                # Up to five attempts total for this Inpla measurement only.
                for attempt in {1..5}; do
                    if (( attempt > 1 )); then sleep "$pause"; fi
                    echo "$graph  threads=$t  run=$run/10  Inpla  attempt=$attempt/5"
                    if (cd "$out/inpla" && timeout 15m "$deps/inpla/inpla" \
                        -t "$t" -Xms "$xms" -Xmt 0 -f "$graph.in") > "$log-Inpla.log" 2>&1; then
                        code=0
                        break
                    else
                        code=$?
                    fi
                    mv "$log-Inpla.log" "$log-Inpla-failed-$attempt.log"
                    echo "Inpla exited $code. See $log-Inpla-failed-$attempt.log" >&2
                    case "$code" in 125|126|127|130|143) exit "$code" ;; esac
                done
                if (( code != 0 )); then echo "Inpla failed after $attempt attempts, continuing" >&2; fi
                sleep "$pause"
                inpla_stats=("$attempt" "$code")
            fi

            echo "$graph  threads=$t  run=$run/10  Bancai"
            timeout 15m "$bancai" \
                -t "$t" -m "$heap" -f "$out/bancai/inputs/$graph.in" > "$log-Bancai.log" 2>&1
            python3 qtree_results.py "$out" "$graph" "$t" "$run" "$block" "${inpla_stats[@]}"
            sleep "$pause"
        done
    done
    python3 qtree_results.py "$out"
done
