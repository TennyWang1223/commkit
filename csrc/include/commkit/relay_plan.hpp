#pragma once
// Host-side route planner of the relaying all_to_all_v kernels.
//
// GPUs are fully connected by one link per ordered pair, so i -> j data goes
// over link i -> j only and the fullest link decides the latency. The planner
// moves part of the fullest pair onto i -> k -> j while that lowers the
// fullest link. Integer arithmetic, ties to the lowest rank: every rank
// computes the same plan from the same matrix, nothing is exchanged.
#include <algorithm>
#include <array>
#include <cstdint>
#include <vector>

namespace commkit {

constexpr int kPlanRanks = 8;
// caps that keep one rank's work list inside a kernel argument
constexpr int kPlanRelaysPerRank = 24; // relays through one rank, and relays towards one rank
constexpr int kPlanMaxRelays     = kPlanRanks * kPlanRelaysPerRank;

using RowMatrix = std::array<int64_t, kPlanRanks * kPlanRanks>; // [src * kPlanRanks + dst]

// rows [off, off + rows) of the i -> j block travel i -> k -> j
struct Relay
{
    int src, dst, via;
    int64_t off, rows;
};

struct RelayPlan
{
    int64_t direct[kPlanRanks][kPlanRanks] = {}; // the first rows of each block, sent directly
    std::vector<Relay> relays;
    int64_t max_link = 0; // rows on the fullest link
    int64_t relayed  = 0; // rows that take a detour
};

// unit: rows moved per step. via_rows: rows a rank can hold for others.
inline RelayPlan planRelays(const RowMatrix& m, int n, int64_t unit, bool relay, int64_t via_rows)
{
    RelayPlan p;
    int64_t link[kPlanRanks][kPlanRanks]              = {};
    int64_t moved[kPlanRanks][kPlanRanks][kPlanRanks] = {};
    int64_t held[kPlanRanks]                          = {};
    int through[kPlanRanks] = {}, towards[kPlanRanks] = {};
    for(int i = 0; i < n; ++i)
        for(int j = 0; j < n; ++j)
        {
            p.direct[i][j] = m[i * kPlanRanks + j];
            link[i][j]     = i == j ? 0 : p.direct[i][j];
        }
    while(relay && n > 2)
    {
        int bi = 0, bj = 1;
        for(int i = 0; i < n; ++i)
            for(int j = 0; j < n; ++j)
                if(link[i][j] > link[bi][bj])
                    bi = i, bj = j;
        const int64_t top = link[bi][bj];
        const int64_t c   = std::min(unit, p.direct[bi][bj]);
        if(c <= 0)
            break;
        int via      = -1;
        int64_t best = 0;
        for(int k = 0; k < n; ++k)
        {
            if(k == bi || k == bj || held[k] + c > via_rows)
                continue;
            if(!moved[bi][bj][k] && (through[k] >= kPlanRelaysPerRank || towards[bj] >= kPlanRelaysPerRank))
                continue;
            const int64_t after = std::max(link[bi][k], link[k][bj]) + c;
            if(after < top - c && (via < 0 || after < best))
                via = k, best = after;
        }
        if(via < 0)
            break;
        if(!moved[bi][bj][via])
            ++through[via], ++towards[bj];
        moved[bi][bj][via] += c;
        held[via] += c;
        p.direct[bi][bj] -= c;
        link[bi][bj] -= c;
        link[bi][via] += c;
        link[via][bj] += c;
        p.relayed += c;
    }
    for(int i = 0; i < n; ++i)
        for(int j = 0; j < n; ++j)
        {
            int64_t off = p.direct[i][j];
            p.max_link  = std::max(p.max_link, link[i][j]);
            for(int k = 0; k < n; ++k)
                if(moved[i][j][k])
                {
                    p.relays.push_back({i, j, k, off, moved[i][j][k]});
                    off += moved[i][j][k];
                }
        }
    return p;
}

} // namespace commkit
