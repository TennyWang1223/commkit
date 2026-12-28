# all_to_all_v / `simple_pull_relay`

An all-to-all with uneven splits (`torch.distributed.all_to_all_single`) for
the 2 / 4 / 8 fully connected GPUs of one node. Part of the fullest pair's rows
takes a detour through a third GPU, so one hot pair no longer decides the
latency.

```python
a2a = commkit.Kernel("all_to_all_v", "simple_pull_relay")
out = a2a.run(x, send_rows, recv_rows)      # rows along dim 0; optional out=
```

## Results

8 x MI355X (gfx950), ROCm 7.2.4, RCCL 2.27.7, torch 2.10, 2026-12-28. Slowest
rank. RCCL is `all_to_all_single` on the nccl backend, measured in the same run.

### Recorded training traffic, TP8

The split matrices of two MoE training workloads, replayed; bf16 rows of 7168
bytes. "even" is the same volume spread evenly.

Single calls, ms (100 iterations):

| call | RCCL P50 | commkit P50 | change | RCCL P95 | commkit P95 |
|---|---|---|---|---|---|
| A, call 1 | 2.871 | **1.506** | -47.5% | 2.922 | 1.515 |
| A, call 2 | 2.897 | **1.517** | -47.6% | 2.981 | 1.527 |
| B, call 1 | 2.630 | **1.962** | -25.4% | 2.671 | 1.971 |
| B, call 2 | 2.803 | **1.971** | -29.7% | 2.850 | 1.985 |
| A, call 1, even | 1.338 | **1.114** | -16.8% | 1.361 | 1.121 |

All 336 all-to-all calls of a step, ms (P50 of 10 iterations, three recorded
steps per workload):

| workload | step 1 | step 2 | step 3 | mean | change |
|---|---|---|---|---|---|
| A | 456.6 -> 311.2 | 456.5 -> 315.3 | 420.4 -> 308.6 | 444.5 -> **311.7** | **-29.9%** |
| B | 408.5 -> 289.0 | 405.4 -> 293.2 | 380.0 -> 287.1 | 397.9 -> **289.8** | **-27.2%** |
| A, even | 300.7 -> 253.4 | 300.9 -> 253.4 | 300.8 -> 253.4 | 300.8 -> 253.4 | -15.8% |
| B, even | 300.9 -> 253.4 | 300.8 -> 253.4 | 300.8 -> 253.4 | 300.9 -> 253.4 | -15.8% |

None of the calls that take RCCL more than 0.5 ms got slower. Tiny calls
(about 50 us) are on par: -5% to +8%, a few us either way.

### Synthetic matrices

`python tests/test_all_to_all_v.py --rccl`: every rank sends 448 MiB, us per
call. "fullest" is the fullest pair over an even split; `relay=0` is this
kernel on the direct links only.

| TP | case | fullest | RCCL | `relay=0` | commkit | vs RCCL |
|---|---|---|---|---|---|---|
| 8 | uniform | 1.00x | 1312 | 1107 | **1107** | -15.6% |
| 8 | hot_pair | 2.60x | 2828 | 2600 | **1346** | -52.4% |
| 8 | hot_receiver | 1.71x | 1951 | 1775 | **1777** | -8.9% |
| 8 | skewed0 | 2.36x | 2536 | 2351 | **1393** | -45.1% |
| 8 | skewed1 | 2.15x | 2376 | 2180 | **1587** | -33.2% |
| 8 | skewed2 | 2.19x | 2402 | 2217 | **1347** | -43.9% |
| 4 | uniform | 1.00x | 2461 | 2098 | **2099** | -14.7% |
| 4 | hot_pair | 2.60x | 5431 | 5130 | **3118** | -42.6% |
| 4 | hot_receiver | 1.55x | 3291 | 3112 | **3111** | -5.5% |
| 4 | skewed0 | 1.75x | 3689 | 3484 | **2541** | -31.1% |
| 4 | skewed1 | 2.12x | 4442 | 4139 | **2552** | -42.5% |
| 4 | skewed2 | 1.67x | 3675 | 3385 | **2790** | -24.1% |
| 2 | uniform | 1.00x | 4419 | 4138 | **4138** | -6.4% |
| 2 | hot_pair | 1.80x | 7591 | 7185 | **7186** | -5.3% |
| 2 | hot_receiver | 1.20x | 5096 | 4840 | **4840** | -5.0% |
| 2 | skewed0 | 0.79x | 3397 | 3236 | **3237** | -4.7% |
| 2 | skewed1 | 1.20x | 5261 | 4949 | **4949** | -5.9% |
| 2 | skewed2 | 1.32x | 5730 | 5430 | **5431** | -5.2% |

Where a detour cannot help: `hot_receiver` (all links into one GPU are full, so
there is no free way in) and TP2 (no third GPU). What is left there is the gain
of the kernel itself.

## How it works

1. **Exchange.** The ranks put their row counts and the IPC handle of their
   input into host shared memory. Everybody sees everything, so a bad call
   raises on every rank instead of hanging.
2. **Plan** (`csrc/include/commkit/relay_plan.hpp`). While it lowers the fullest
   link, move 1.75 MiB of the fullest pair i -> j onto i -> k -> j, k being the
   GPU whose two links stay emptiest. Integers only, ties to the lowest rank:
   every rank gets the same plan. Plans are cached per matrix.
3. **Copy**, one kernel per rank, remote reads only, straight out of the peers'
   inputs. Each incoming link is a queue: first the rows this rank relays, into
   its relay buffer; then the direct rows; last the rows others relayed for it,
   from their relay buffers. Workgroups that run out of work help the fullest
   queue.
4. **Barrier.** The kernel ends when every rank has read all it needs, so the
   input can be reused right after, in stream order.

Choices that mattered:

- **Relays only pull.** When the relaying GPU also wrote into the target, A
  call 1 took 2.17 ms instead of 1.50: reading one peer while writing another
  slows down the GPU's own pulls.
- **One remote load in flight per thread.** More congests the links (16
  workgroups per link, ms):

  | loads in flight | A 1 | A 2 | B 1 | B 2 | A 1, even |
  |---|---|---|---|---|---|
  | **1** | 1.507 | 1.536 | 2.002 | 2.015 | 1.122 |
  | 2 | 1.502 | 1.600 | 2.025 | 2.148 | 1.125 |
  | 4 | 1.529 | 1.676 | 2.091 | 2.295 | 1.150 |

  The rank's own block crosses no link and uses 4; with 1, TP2 `skewed0` was
  slower than RCCL.

## Limits

- One node, 2 / 4 / 8 GPUs, contiguous tensors, rows a multiple of 16 bytes.
- Not capturable into a graph: each call plans on the host, and waits there for
  the other ranks to make the same call.
- The input must be exportable over hipIpc: PyTorch's default allocator, not
  expandable segments.
- 256 MiB relay buffer per GPU (`max_bytes`); the planner stays within it.
- Tuned and tested on gfx950 only. gfx942 shares the code but has not been run;
  there is no gfx1250 version.
