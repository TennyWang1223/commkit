#pragma once
// all_to_all_v, simple proto, pull, with relays through a third GPU.
//
// Every incoming link of this rank is one queue of pieces, in this order:
//   1. rows this rank relays: peer's input -> this rank's relay buffer
//   2. the peer's direct rows: peer's input -> output
//   3. rows the peer relayed for this rank: peer's relay buffer -> output
// plus a queue for the rank's own block. Only remote reads, no remote data
// writes: a GPU that reads one peer and writes another at the same time slows
// its own pulls down by about half. Relayed rows are pulled first and picked
// up last, so they have normally landed before anybody waits for them.
//
// Blocks claim chunks of their queue; when it is empty they help the fullest
// queue that has fewer than `helpers` blocks. The last block to finish runs
// the final barrier and resets the counters.
#include "gfx9/proto/arch.cuh"

namespace commkit::gfx9 {

constexpr int kA2avThreads   = 256;
constexpr int kA2avMaxBlocks = 512;
constexpr int kA2avMaxPieces = 60;  // kMaxRanks direct + 2 * kPlanRelaysPerRank relayed, rounded up
constexpr int kA2avMaxRelays = 192; // kPlanMaxRelays

struct A2avSignal // uncached, IPC
{
    alignas(128) uint32_t start[kMaxRanks];
    alignas(128) uint32_t end[kMaxRanks];
    alignas(128) uint32_t landed[kA2avMaxRelays]; // relay r is complete in its via rank's buffer
};

struct A2avSignals
{
    A2avSignal* ptrs[kMaxRanks];
};

struct A2avCounters // rank-local
{
    uint32_t next[kMaxRanks];   // next chunk of each queue
    int32_t active[kMaxRanks];  // blocks working on each queue
    uint32_t landed[kA2avMaxPieces];
    uint32_t done;
    uint64_t begin, finish, queue_end[kMaxRanks]; // 100 MHz clock, diagnostics
};

struct A2avPiece
{
    const char* src;
    char* dst;
    uint64_t bytes;
    uint32_t chunk0;    // first chunk of the piece in its queue
    int16_t wait;       // relay to wait for, -1: none
    int16_t notify;     // relay this piece completes, -1: none
    int32_t notify_rank;
};

struct A2avQueue
{
    uint32_t piece0, piece1, chunks, peer;
};

struct A2avArgs // passed by value, at most 4 KiB
{
    A2avPiece pieces[kA2avMaxPieces];
    A2avQueue queues[kMaxRanks];
    uint8_t block_queue[kA2avMaxBlocks];
    A2avSignals sg;
    A2avCounters* counters;
    uint32_t epoch, chunk_bytes;
    int num_queues, helpers, rank, ngpus;
};
static_assert(sizeof(A2avArgs) <= 4096);

// Threads whose bit is set in mask wait until their flag reached epoch
// (wrap-safe), then the block acquires what the flags' writers released.
DINLINE void a2avWait(const uint32_t* flags, uint32_t mask, uint32_t epoch)
{
    if(threadIdx.x < 32 && ((mask >> threadIdx.x) & 1))
        while((int32_t)(__scoped_atomic_load_n(&flags[threadIdx.x], __ATOMIC_RELAXED, __MEMORY_SCOPE_SYSTEM) -
                        epoch) < 0)
            ;
    __syncthreads();
    __scoped_atomic_thread_fence(__ATOMIC_ACQUIRE, __MEMORY_SCOPE_SYSTEM);
}

// One remote load in flight per thread, on purpose: with every link busy, 2 or
// 4 (the loop unrolled, loads first) were 2% / 6% slower on average and up to
// 14% slower on a skewed matrix, whatever the number of blocks per link.
// The rank's own block has no link to congest and takes 4.
template <int InFlight>
DINLINE void a2avCopyChunk(const char* src, char* dst, uint64_t off, uint64_t end)
{
    constexpr uint64_t step = kA2avThreads * 16;
    for(uint64_t x = off + threadIdx.x * 16; x < end; x += step * InFlight)
    {
        u32x4 v[InFlight];
#pragma unroll
        for(int u = 0; u < InFlight; ++u)
            if(x + u * step < end)
                v[u] = *reinterpret_cast<const u32x4*>(src + x + u * step);
        __builtin_amdgcn_sched_barrier(0); // loads first
#pragma unroll
        for(int u = 0; u < InFlight; ++u)
            if(x + u * step < end)
                *reinterpret_cast<u32x4*>(dst + x + u * step) = v[u];
    }
}

__global__ void __launch_bounds__(kA2avThreads) a2avSimplePullRelay(A2avArgs a)
{
    __shared__ int shared;
    A2avCounters* c   = a.counters;
    A2avSignal* self  = a.sg.ptrs[a.rank];
    const int t       = threadIdx.x;
    if(blockIdx.x == 0)
    {
        // this rank's input can be read
        __scoped_atomic_thread_fence(__ATOMIC_RELEASE, __MEMORY_SCOPE_SYSTEM);
        if(t == 0)
            c->begin = wall_clock64();
        if(t < a.ngpus)
            __scoped_atomic_store_n(
                &a.sg.ptrs[t]->start[a.rank], a.epoch, __ATOMIC_RELEASE, __MEMORY_SCOPE_SYSTEM);
    }
    int q = a.block_queue[blockIdx.x];
    if(t == 0)
        atomicAdd(&c->active[q], 1);
    while(q >= 0)
    {
        const A2avQueue queue = a.queues[q];
        a2avWait(self->start, 1u << queue.peer, a.epoch);
        int cur = -1;
        A2avPiece piece{};
        while(true)
        {
            if(t == 0)
                shared = (int)atomicAdd(&c->next[q], 1u);
            __syncthreads();
            const uint32_t chunk = (uint32_t)shared;
            __syncthreads();
            if(chunk >= queue.chunks)
                break;
            // a block's chunks only grow, so the piece only moves forward
            int p = cur < 0 ? (int)queue.piece0 : cur;
            while(p + 1 < (int)queue.piece1 && a.pieces[p + 1].chunk0 <= chunk)
                ++p;
            if(p != cur)
            {
                cur   = p;
                piece = a.pieces[p];
                if(piece.wait >= 0)
                    a2avWait(&self->landed[piece.wait], 1u, a.epoch);
            }
            const uint64_t off = (uint64_t)(chunk - piece.chunk0) * a.chunk_bytes;
            const uint64_t end = off + a.chunk_bytes < piece.bytes ? off + a.chunk_bytes : piece.bytes;
            if((int)queue.peer == a.rank)
                a2avCopyChunk<4>(piece.src, piece.dst, off, end);
            else
                a2avCopyChunk<1>(piece.src, piece.dst, off, end);
            if(piece.notify >= 0)
            {
                __scoped_atomic_thread_fence(__ATOMIC_SEQ_CST, __MEMORY_SCOPE_SYSTEM);
                __syncthreads();
                const uint32_t chunks = (uint32_t)((piece.bytes + a.chunk_bytes - 1) / a.chunk_bytes);
                if(t == 0 && atomicAdd(&c->landed[cur], 1u) == chunks - 1)
                {
                    __scoped_atomic_thread_fence(__ATOMIC_SEQ_CST, __MEMORY_SCOPE_SYSTEM);
                    __scoped_atomic_store_n(&a.sg.ptrs[piece.notify_rank]->landed[piece.notify],
                                            a.epoch,
                                            __ATOMIC_RELEASE,
                                            __MEMORY_SCOPE_SYSTEM);
                }
            }
        }
        // the queue is empty: help the one with the most chunks left
        if(t == 0)
        {
            c->queue_end[q] = wall_clock64();
            atomicSub(&c->active[q], 1);
            int best      = -1;
            uint32_t most = 0;
            for(int i = 0; i < a.num_queues; ++i)
            {
                const uint32_t next = __atomic_load_n(&c->next[i], __ATOMIC_RELAXED);
                const uint32_t left = next < a.queues[i].chunks ? a.queues[i].chunks - next : 0;
                if(left > most && __atomic_load_n(&c->active[i], __ATOMIC_RELAXED) < a.helpers)
                    most = left, best = i;
            }
            if(best >= 0 && atomicAdd(&c->active[best], 1) >= a.helpers)
            {
                atomicSub(&c->active[best], 1);
                best = -1;
            }
            shared = best;
        }
        __syncthreads();
        q = shared;
        __syncthreads();
    }
    // count this block as done once its stores have landed
    __scoped_atomic_thread_fence(__ATOMIC_SEQ_CST, __MEMORY_SCOPE_SYSTEM);
    __syncthreads();
    if(t == 0)
        shared = atomicAdd(&c->done, 1u) == gridDim.x - 1;
    __syncthreads();
    if(shared)
    {
        // nobody reads this rank's input or relay buffer after this barrier
        __scoped_atomic_thread_fence(__ATOMIC_SEQ_CST, __MEMORY_SCOPE_SYSTEM);
        if(t < a.ngpus)
            __scoped_atomic_store_n(
                &a.sg.ptrs[t]->end[a.rank], a.epoch, __ATOMIC_RELEASE, __MEMORY_SCOPE_SYSTEM);
        a2avWait(self->end, (1u << a.ngpus) - 1, a.epoch);
        if(t < kMaxRanks)
        {
            c->next[t]   = 0;
            c->active[t] = 0;
        }
        if(t < kA2avMaxPieces)
            c->landed[t] = 0;
        if(t == 0)
        {
            c->done   = 0;
            c->finish = wall_clock64();
        }
    }
}

} // namespace commkit::gfx9
