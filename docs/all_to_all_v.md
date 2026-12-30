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

8 x MI355X (gfx950), ROCm 7.2.4, RCCL 2.27.7, torch 2.10. RCCL is
`all_to_all_single` on the nccl backend, measured in the same run.

### Recorded training traffic, TP8

**What is measured.** Only the all-to-all calls of a training step, not the
training step itself. The split matrices (how many rows each rank sends to each
other rank) were recorded in real training runs of two MoE models, A and B, cut
to 8 layers, three steps each. They are replayed here in the recorded order,
without the model and with dummy data in the rows.

One step makes 336 all-to-all calls: 8 micro-batches x 7 MoE layers x 6 calls,
three in the forward pass (tokens to the experts, their probabilities, results
back) and the same three in the backward pass.

- 224 large ones: bf16 rows of 7168 bytes, 448 MiB per rank on average. These
  are compared.
- 112 small ones: the probabilities, 4 bytes per row. commkit takes rows of a
  multiple of 16 bytes only, so RCCL does them on both sides.

**How it is timed.** End to end, 2026-12-30: all ranks start at the same moment,
the clock stops when the rank's GPU is idle again, and the slowest rank counts.
So the row-count exchange, the planning, the launch and the kernel are all in.
RCCL and commkit are timed the same way, alternating. "even" is the same volume
spread evenly.

Single calls, ms (100 iterations):

| call | RCCL P50 | commkit P50 | change | RCCL P95 | commkit P95 |
|---|---|---|---|---|---|
| A, call 1 | 2.866 | **1.532** | -46.5% | 2.897 | 1.562 |
| A, call 2 | 2.872 | **1.541** | -46.3% | 2.910 | 1.559 |
| B, call 1 | 2.628 | **1.988** | -24.4% | 2.666 | 2.003 |
| B, call 2 | 2.795 | **1.996** | -28.6% | 2.846 | 2.010 |
| A, call 1, even | 1.355 | **1.135** | -16.2% | 1.379 | 1.143 |

All 336 all-to-all calls of a training step, back to back, ms (P50 of 10
iterations), RCCL -> commkit:

| model | step 1 | step 2 | step 3 | mean | change |
|---|---|---|---|---|---|
| A | 454.5 -> 309.4 | 454.7 -> 313.4 | 418.7 -> 306.7 | 442.6 -> **309.8** | **-30.0%** |
| B | 406.6 -> 287.1 | 403.6 -> 291.3 | 377.9 -> 285.3 | 396.0 -> **287.9** | **-27.3%** |

Timed one by one, none of the 224 large calls of any of the six steps is slower
than RCCL: they take 0.53x to 0.90x its time.

**What it does not say.** A training step does not get 30% faster: its compute,
its other collectives and the optimizer are not in these numbers. In training
the ranks also reach a call at different times and may share the links with
other traffic; that has not been measured.

**Planning** takes 2.2 us (median; at most 9.5 us) over the 672 recorded
matrices, on an EPYC 9575F.

**The first call on a new allocation is slower than RCCL.** The peers have to
map the input once: 4.27 ms against 2.88 ms for A, call 1. From the second call
on that memory it is 1.54 ms. The tables above do not contain this cost.
PyTorch's allocator reuses memory, so it should be rare after the first steps;
not checked in training.

### Synthetic matrices

`python tests/test_all_to_all_v.py --rccl`: every rank sends 448 MiB, us per
call. "fullest" is the fullest pair over an even split; `relay=0` is this
kernel on the direct links only. Timed end to end like the
recorded traffic, planning included: each call alone, median of 100, 2026-12-30.
A second run came out within 1%.

| TP | case | fullest | RCCL | `relay=0` | commkit | vs RCCL |
|---|---|---|---|---|---|---|
| 8 | uniform | 1.00x | 1358 | 1140 | **1139** | -16.1% |
| 8 | hot_pair | 2.60x | 2873 | 2631 | **1380** | -52.0% |
| 8 | hot_receiver | 1.71x | 1999 | 1809 | **1808** | -9.6% |
| 8 | skewed0 | 2.36x | 2580 | 2387 | **1436** | -44.3% |
| 8 | skewed1 | 2.15x | 2403 | 2211 | **1630** | -32.2% |
| 8 | skewed2 | 2.19x | 2438 | 2247 | **1392** | -42.9% |
| 4 | uniform | 1.00x | 2491 | 2128 | **2127** | -14.6% |
| 4 | hot_pair | 2.60x | 5477 | 5157 | **3147** | -42.5% |
| 4 | hot_receiver | 1.55x | 3339 | 3142 | **3139** | -6.0% |
| 4 | skewed0 | 1.75x | 3749 | 3515 | **2572** | -31.4% |
| 4 | skewed1 | 2.12x | 4476 | 4171 | **2578** | -42.4% |
| 4 | skewed2 | 1.67x | 3688 | 3413 | **2818** | -23.6% |
| 2 | uniform | 1.00x | 4431 | 4167 | **4164** | -6.0% |
| 2 | hot_pair | 1.80x | 7636 | 7204 | **7204** | -5.7% |
| 2 | hot_receiver | 1.20x | 5138 | 4860 | **4858** | -5.4% |
| 2 | skewed0 | 0.79x | 3417 | 3256 | **3254** | -4.8% |
| 2 | skewed1 | 1.20x | 5262 | 4970 | **4970** | -5.5% |
| 2 | skewed2 | 1.32x | 5765 | 5451 | **5449** | -5.5% |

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
   every rank gets the same plan. Every call plans anew, plans are not cached.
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
  workgroups per link, ms, GPU event times):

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
