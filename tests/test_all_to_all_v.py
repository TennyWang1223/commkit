"""all_to_all_v: accuracy and latency of every kernel of this GPU's arch.

How to run:
    python tests/test_all_to_all_v.py                    # TP 2 / 4 / 8, every kernel
    python tests/test_all_to_all_v.py -t 8 --rccl        # RCCL's all_to_all_single next to them
    python tests/test_all_to_all_v.py -t 8 --no-acc -k "simple_pull_relay:chunk=131072"
Arguments:
    -t  world sizes          -k  kernels, name[:key=value[;key=value]]
    -r  rows each rank sends in the latency test (3584 bf16 per row)
    --rccl  also time RCCL (the only test here that uses it)
    --no-acc / --no-perf
Accuracy: bit for bit against the rows each rank must receive, computed
locally, on uniform, empty, one-row, single-pair, hot-row / hot-column and
random matrices, varying row widths and offsets; new data on each of three
calls per matrix, and allocations dropped in between. The route planner is
checked on random matrices: same plan twice, every row sent exactly once, the
fullest link never fuller than without relays. Bad calls raise on every rank.
Latency: median of 20 x 20 eager calls, us per call on the slowest rank.
relay=False is the same kernel on the direct links only.
"""

from __future__ import annotations

import argparse
import random
import sys
from pathlib import Path

import pandas as pd
import torch
import torch.distributed as dist

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))  # the repo root, for `import commkit`
import commkit  # noqa: E402
from utils import init_dist, kernel_label, launch, parse_kernels, print_table, report_accuracy, time_us  # noqa: E402

CONFIGS = {"simple_pull_relay": [{"relay": 0}]}
ITERS = 20
WIDTH = 3584
MiB = 1 << 20


# --------------------------------------------------------------------- cases
def accuracy_cases(n: int) -> dict[str, list[list[int]]]:
    rnd = random.Random(n)

    def full(v):
        return [[v] * n for _ in range(n)]

    cases = {"uniform": full(4096), "empty": full(0), "one_row": full(1)}
    m = full(0)
    m[n - 1][0] = 30000
    cases["one_pair"] = m
    m = full(2048)
    m[n - 1] = [0] * n
    cases["silent_rank"] = m
    m = full(2048)
    for row in m:
        row[0] = 0
    cases["deaf_rank"] = m
    m = full(64)
    m[0][1], m[1][0], m[n - 1][1] = 40000, 30000, 25000
    cases["extreme"] = m
    cases["hot_receiver"] = [[20000 if j == 0 else 300 for j in range(n)] for _ in range(n)]
    cases["hot_sender"] = [[20000 if i == 0 else 300 for _ in range(n)] for i in range(n)]
    for t in range(16):
        hi = rnd.choice([5, 700, 9000, 20000])
        cases[f"random{t}"] = [[rnd.choice([0, 1, rnd.randint(0, hi), hi]) for _ in range(n)] for _ in range(n)]
    return cases


def split(weights: list[float], total: int) -> list[int]:
    rows = [int(total * w / sum(weights)) for w in weights]
    rows[rows.index(max(rows))] += total - sum(rows)
    return rows


def latency_cases(n: int, rows: int) -> dict[str, list[list[int]]]:
    """Each rank sends `rows` rows; the cases differ in where they go."""
    rnd = random.Random(0)
    hot, cold = min(2.6, 0.9 * n), [1.0] * n
    pair = [hot] + [(n - hot) / (n - 1)] * (n - 1)
    receiver = [1.9 if n > 2 else 1.5] + [1.0] * (n - 1)
    cases = {
        "uniform": [split(cold, rows) for _ in range(n)],
        "hot_pair": [split(pair if i == n - 1 else cold, rows) for i in range(n)],
        "hot_receiver": [split(receiver, rows) for _ in range(n)],
    }
    for t in range(3):
        cases[f"skewed{t}"] = [split([2.718 ** rnd.gauss(0, 0.4) for _ in range(n)], rows) for _ in range(n)]
    return cases


# ------------------------------------------------------------------ accuracy
def rows_of(src: int, first: int, rows: int, words: int, salt: int) -> torch.Tensor:
    """Rows [first, first + rows) of rank src's input as int32 words."""
    x = torch.arange(first * words, (first + rows) * words, device="cuda")
    return ((x * 2654435761 + src * 97 + salt * 1000003) & 0x7FFFFFFF).int().view(rows, words)


def check_accuracy(k, rank, n, label):
    rnd = random.Random(7)  # the same draws on every rank
    out_rows = []
    for c, (name, m) in enumerate(accuracy_cases(n).items()):
        words = WIDTH // 2 if c % 3 else 4 * rnd.randint(1, 450)
        pad = c % 4  # inputs and outputs that start inside an allocation
        send, recv = m[rank], [row[rank] for row in m]
        a = torch.empty(sum(send) + pad, words, dtype=torch.int32, device="cuda")
        b = torch.empty(sum(recv) + pad, words, dtype=torch.int32, device="cuda")
        x, out = a[pad:], b[pad:]
        bad = 0
        for it in range(3):
            x.copy_(rows_of(rank, 0, sum(send), words, c * 8 + it))
            out.fill_(-1)
            k.run(x.view(torch.bfloat16), send, recv, out=out.view(torch.bfloat16))
            want = [rows_of(s, sum(m[s][:rank]), recv[s], words, c * 8 + it) for s in range(n)]
            bad += int((out != torch.cat(want)).sum())
        out_rows.append(dict(kernel=label, dtype="bytes", case=name, status="ok" if not bad else f"{bad} words differ"))
        del a, b, x, out
        if c % 5 == 4:  # peers must notice that an address holds a new allocation
            torch.cuda.synchronize()
            dist.barrier()
            torch.cuda.empty_cache()
    return out_rows


def check_errors(k, rank, n) -> str:
    """Calls the kernel must refuse, on every rank, and stay usable."""
    x = torch.ones(n, 8, device="cuda")
    ones, problems = [1] * n, []

    def expect(what, fn):
        try:
            fn()
            problems.append(f"{what}: did not raise")
        except (ValueError, RuntimeError):
            pass

    expect("row counts that disagree", lambda: k.run(x, ones, [2] + ones[1:] if rank == 0 else ones))
    expect("row size that differs", lambda: k.run(x if rank else torch.ones(n, 4, device="cuda"), ones, ones))
    expect("rows of 4 bytes", lambda: k.run(torch.ones(n, device="cuda"), ones, ones))
    expect("send_rows off", lambda: k.run(x, [2] * n, ones))
    expect("overlap", lambda: k.run(x, ones, ones, out=x))
    if not torch.equal(k.run(x, ones, ones), x):
        problems.append("wrong result after refused calls")
    return "; ".join(problems) or "ok"


def check_plan(plan, n) -> str:
    rnd = random.Random(3)
    for _ in range(300):
        m = [[rnd.choice([0, 1, 7, 300, 20000, rnd.randint(0, 9000)]) for _ in range(n)] for _ in range(n)]
        direct, relays, fullest = plan(m, 256)
        if plan(m, 256) != (direct, relays, fullest):
            return "plan is not deterministic"
        sent = [list(row) for row in direct]
        link = [[0 if i == j else direct[i][j] for j in range(n)] for i in range(n)]
        for src, dst, via, off, rows in relays:
            if via in (src, dst) or off != sent[src][dst]:
                return "bad relay"
            sent[src][dst] += rows
            link[src][via] += rows
            link[via][dst] += rows
        before = max(m[i][j] for i in range(n) for j in range(n) if i != j)
        if sent != m or max(map(max, link)) != fullest or fullest > before:
            return "rows lost or the fullest link got fuller"
    return "ok"


# ------------------------------------------------------------------- latency
def measure_latency(run, rank, n, rows, label):
    res = []
    for name, m in latency_cases(n, rows).items():
        send, recv = m[rank], [row[rank] for row in m]
        x = torch.ones(sum(send), WIDTH, dtype=torch.bfloat16, device="cuda")
        out = torch.empty(sum(recv), WIDTH, dtype=torch.bfloat16, device="cuda")

        def call(x=x, send=send, recv=recv, out=out):
            run(x, send, recv, out)

        def many(call=call):
            for _ in range(ITERS):
                call()

        for _ in range(5):
            call()
        torch.cuda.synchronize()
        fullest = max(m[i][j] for i in range(n) for j in range(n) if i != j) * n / rows
        res.append(dict(case=name, fullest=fullest, kernel=label, us=time_us(many, call, ITERS)))
    return res


def worker(rank, world_size, port, kernels, args):
    init_dist(rank, world_size, port)
    acc, perf = [], []
    if args.rccl and not args.no_perf:
        group = dist.new_group(backend="nccl")

        def rccl(x, send, recv, out):
            dist.all_to_all_single(out, x, recv, send, group=group)

        perf += measure_latency(rccl, rank, world_size, args.rows, "rccl")
    for name, cfg in kernels:
        label = kernel_label(name, cfg)
        k = commkit.Kernel("all_to_all_v", name, **cfg)
        if rank == 0:
            print(f"[tp{world_size}] {label}", flush=True)
        if not args.no_acc:
            acc += check_accuracy(k, rank, world_size, label)
            acc.append(dict(kernel=label, dtype="bytes", case="bad calls", status=check_errors(k, rank, world_size)))
            if hasattr(k.op.mod, "plan"):
                acc.append(dict(kernel=label, dtype="bytes", case="plan", status=check_plan(k.op.mod.plan, world_size)))
        if not args.no_perf:

            def run(x, send, recv, out, k=k):
                k.run(x, send, recv, out=out)

            perf += measure_latency(run, rank, world_size, args.rows, label)
        k.close()
    dist.destroy_process_group()
    return acc, perf


def report_perf(title, ranks_rows):
    cells: dict = {}
    for rows in ranks_rows:
        for row in rows:
            line = cells.setdefault((row["case"], f"{row['fullest']:.2f}x"), {})
            line[row["kernel"]] = max(line.get(row["kernel"], 0.0), row["us"])
    df = pd.DataFrame(list(cells.values()))
    df.index = pd.MultiIndex.from_tuples(list(cells), names=["case", "fullest pair / even"])
    print_table(title, df.map(lambda v: f"{v:.0f}"))


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("-t", "--tp", default="2,4,8")
    parser.add_argument("-k", "--kernels", default="")
    parser.add_argument("-r", "--rows", type=int, default=65536)
    parser.add_argument("--rccl", action="store_true")
    parser.add_argument("--no-acc", action="store_true")
    parser.add_argument("--no-perf", action="store_true")
    args = parser.parse_args(argv)
    available = [k.name for k in commkit.list_kernels("all_to_all_v")]
    if not available:
        print("no all_to_all_v kernel for this arch")
        return 0
    kernels = parse_kernels(args.kernels, available, CONFIGS)
    failed = []
    for ws in [int(t) for t in args.tp.split(",") if int(t) <= torch.cuda.device_count()]:
        try:
            ranks = launch(worker, ws, kernels, args)
        except RuntimeError as err:
            print(f"\n[tp{ws}] FAILED\n{err}")
            failed.append(f"tp{ws}: {str(err).splitlines()[0]}")
            continue
        if not args.no_acc:
            failed += report_accuracy(f"[tp{ws}] all_to_all_v accuracy (bit for bit)", [r[0] for r in ranks])
        if not args.no_perf:
            mib = args.rows * WIDTH * 2 / MiB
            title = f"[tp{ws}] all_to_all_v, {mib:.0f} MiB sent per rank, us per call (slowest rank)"
            report_perf(title, [r[1] for r in ranks])
    print("\nall passed" if not failed else f"\n{len(failed)} failure(s)")
    return 1 if failed else 0


def test_all_to_all_v():  # pytest entry: the full default run
    assert main([]) == 0


if __name__ == "__main__":
    sys.exit(main())
