#include <fcntl.h>
#include <sched.h>
#include <sys/mman.h>
#include <unistd.h>

#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <map>
#include <utility>

#include "commkit/host.hpp"
#include "commkit/relay_plan.hpp"
#include "gfx9/kernel/all_to_all_v/pull/simple_pull_relay.cuh"

using namespace commkit;
using namespace commkit::gfx9;

static_assert(kPlanRanks == kMaxRanks && kPlanMaxRelays <= kA2avMaxRelays);
static_assert(kMaxRanks + 2 * kPlanRelaysPerRank <= kA2avMaxPieces);

namespace {

// max_bytes: what a rank can hold for others
std::vector<ScratchSpec> scratchSpec(int64_t max_bytes, int)
{
    return {{"signal", (int64_t)sizeof(A2avSignal), true, true, 0},
            {"relay", max_bytes, true, false, -1},
            {"counters", (int64_t)sizeof(A2avCounters), false, false, 0}};
}

// ---------------------------------------------------------------------------
// Unlike the other launch files this one keeps host state: each call exchanges
// the row counts and the input's IPC handle through host shared memory (the
// ranks are processes of one node), plans the relays and launches one kernel.
// ---------------------------------------------------------------------------
constexpr int kRing = 256; // calls a rank may be ahead of the slowest one

struct Message
{
    std::atomic<uint64_t> seq;
    int64_t send[kMaxRanks], recv[kMaxRanks], row_bytes;
    uint64_t base, id, off; // the input's allocation, its unique id, offset in it
    int32_t error;          // the input could not be exported
    hipIpcMemHandle_t handle;
};

struct Board
{
    std::atomic<uint64_t> read[kMaxRanks]; // last call whose messages the rank has read
    Message msg[kMaxRanks][kRing];
};

class RelayExchange
{
    public:
    RelayExchange(const std::string& shm,
                  bool create,
                  int rank,
                  int ngpus,
                  const std::vector<int64_t>& signals,
                  const std::vector<int64_t>& relay_bufs,
                  int64_t counters,
                  int64_t relay_bytes,
                  int64_t relay_unit,
                  bool relay,
                  int groups,
                  int self_groups,
                  int helpers,
                  int chunk_bytes)
        : rank_(rank),
          n_(ngpus),
          sg_(toPeers<A2avSignals>(signals)),
          relay_bufs_(relay_bufs),
          counters_(toPtr<A2avCounters>(counters)),
          relay_bytes_(relay_bytes),
          relay_unit_(relay_unit),
          relay_(relay),
          groups_(groups),
          self_groups_(self_groups),
          helpers_(helpers),
          chunk_(chunk_bytes)
    {
        const int fd = shm_open(shm.c_str(), create ? O_CREAT | O_EXCL | O_RDWR : O_RDWR, 0600);
        if(fd < 0)
            throw std::runtime_error("shm_open " + shm + ": " + std::strerror(errno));
        const bool sized = !create || ftruncate(fd, sizeof(Board)) == 0;
        void* p = sized ? mmap(nullptr, sizeof(Board), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0) : MAP_FAILED;
        ::close(fd);
        if(p == MAP_FAILED)
            throw std::runtime_error("mapping " + shm + ": " + std::strerror(errno));
        board_ = static_cast<Board*>(p);
    }

    ~RelayExchange()
    {
        if(board_)
            munmap(board_, sizeof(Board));
    }

    // the stream has drained; unmaps the peers' inputs
    void close()
    {
        for(auto& [key, m] : inputs_)
            CK_HIP_CHECK(hipIpcCloseMemHandle(m.second));
        inputs_.clear();
    }

    void launch(int64_t src,
                int64_t dst,
                const std::vector<int64_t>& send,
                const std::vector<int64_t>& recv,
                int64_t row_bytes,
                int64_t stream)
    {
        const uint64_t seq = ++seq_;
        if(seq > kRing)
            for(int r = 0; r < n_; ++r)
                spin(board_->read[r], seq - kRing, r);
        Message& mine = board_->msg[rank_][seq % kRing];
        std::copy(send.begin(), send.end(), mine.send);
        std::copy(recv.begin(), recv.end(), mine.recv);
        mine.row_bytes = row_bytes;
        mine.error     = exportInput(src, mine);
        mine.seq.store(seq, std::memory_order_release);

        // every rank sees every message, so all of them raise on a bad call
        RowMatrix m{};
        std::array<Message*, kMaxRanks> all{};
        for(int r = 0; r < n_; ++r)
        {
            all[r] = &board_->msg[r][seq % kRing];
            spin(all[r]->seq, seq, r);
            std::copy(all[r]->send, all[r]->send + n_, &m[r * kMaxRanks]);
        }
        std::string bad;
        for(int r = 0; r < n_ && bad.empty(); ++r)
        {
            if(all[r]->error)
                bad = "rank " + std::to_string(r) + ": the input cannot be exported over hipIpc (" +
                      hipGetErrorString((hipError_t)all[r]->error) +
                      "); PyTorch expandable segments are not supported";
            else if(all[r]->row_bytes != all[0]->row_bytes)
                bad = "row size differs across ranks";
            for(int s = 0; s < n_ && bad.empty(); ++s)
                if(all[r]->recv[s] != all[s]->send[r])
                    bad = "rank " + std::to_string(r) + " expects " + std::to_string(all[r]->recv[s]) +
                          " rows from rank " + std::to_string(s) + ", which sends " +
                          std::to_string(all[s]->send[r]);
        }
        const char* in[kMaxRanks] = {};
        if(bad.empty())
            for(int r = 0; r < n_; ++r)
                in[r] = r == rank_ ? toPtr<char>(src) : mapInput(r, *all[r], toStream(stream));
        board_->read[rank_].store(seq, std::memory_order_release);
        if(!bad.empty())
            throw std::invalid_argument(bad);

        auto it = plans_.find({m, row_bytes});
        if(it == plans_.end())
        {
            if(plans_.size() >= 4096)
                plans_.clear();
            const int64_t unit = std::max<int64_t>(1, relay_unit_ / row_bytes);
            it = plans_.emplace(std::make_pair(m, row_bytes), planRelays(m, n_, unit, relay_, relay_bytes_ / row_bytes))
                     .first;
        }
        launchPlan(m, it->second, in, toPtr<char>(dst), row_bytes, (uint32_t)seq, toStream(stream));
    }

    // of the last call, which must have finished: (kernel us, [(peer, rows, relayed rows, end us)])
    std::pair<double, std::vector<std::tuple<int, int64_t, int64_t, double>>> lastTimes() const
    {
        A2avCounters c;
        CK_HIP_CHECK(hipMemcpy(&c, counters_, sizeof(c), hipMemcpyDeviceToHost));
        std::vector<std::tuple<int, int64_t, int64_t, double>> queues;
        for(size_t q = 0; q < last_.size(); ++q)
            queues.emplace_back(last_[q][0], last_[q][1], last_[q][2], (int64_t)(c.queue_end[q] - c.begin) / 100.0);
        return {(int64_t)(c.finish - c.begin) / 100.0, queues};
    }

    private:
    using Clock = std::chrono::steady_clock;

    static void spin(const std::atomic<uint64_t>& v, uint64_t want, int rank)
    {
        const auto start = Clock::now();
        for(int64_t i = 0; v.load(std::memory_order_acquire) < want; ++i)
        {
            if(i < 2000)
                continue;
            sched_yield();
            if(Clock::now() - start > std::chrono::seconds(300))
                throw std::runtime_error("all_to_all_v: rank " + std::to_string(rank) + " did not join the call in 300 s");
        }
    }

    int exportInput(int64_t src, Message& msg)
    {
        msg.base = msg.id = msg.off = 0;
        if(src == 0) // an empty input
            return 0;
        hipDeviceptr_t base = nullptr;
        size_t size         = 0;
        unsigned long long id = 0;
        hipError_t err = hipMemGetAddressRange(&base, &size, toPtr<void>(src));
        if(err == hipSuccess)
            err = hipPointerGetAttribute(&id, HIP_POINTER_ATTRIBUTE_BUFFER_ID, base);
        if(err == hipSuccess)
        {
            const auto key = std::make_pair((uint64_t)base, (uint64_t)id);
            auto it        = handles_.find(key);
            if(it == handles_.end())
            {
                hipIpcMemHandle_t h;
                err = hipIpcGetMemHandle(&h, base);
                if(err == hipSuccess)
                    it = handles_.emplace(key, h).first;
            }
            if(err == hipSuccess)
            {
                msg.base   = key.first;
                msg.id     = key.second;
                msg.off    = (uint64_t)src - key.first;
                msg.handle = it->second;
            }
        }
        if(err != hipSuccess)
            hipGetLastError(); // clear it, or the next launch reports it
        return (int)err;
    }

    const char* mapInput(int r, const Message& msg, hipStream_t stream)
    {
        if(msg.base == 0)
            return nullptr;
        const auto key = std::make_pair(r, msg.base);
        auto it        = inputs_.find(key);
        if(it != inputs_.end() && it->second.first != msg.id)
        {
            // the peer freed that allocation and got a new one at the same address
            CK_HIP_CHECK(hipStreamSynchronize(stream));
            CK_HIP_CHECK(hipIpcCloseMemHandle(it->second.second));
            inputs_.erase(it);
            it = inputs_.end();
        }
        if(it == inputs_.end())
        {
            void* p = nullptr;
            CK_HIP_CHECK(hipIpcOpenMemHandle(&p, msg.handle, hipIpcMemLazyEnablePeerAccess));
            it = inputs_.emplace(key, std::make_pair(msg.id, p)).first;
        }
        return static_cast<const char*>(it->second.second) + msg.off;
    }

    void launchPlan(const RowMatrix& m,
                    const RelayPlan& plan,
                    const char* const* in,
                    char* out,
                    int64_t row_bytes,
                    uint32_t epoch,
                    hipStream_t stream)
    {
        // row offset of the src -> dst block in src's input / dst's output
        auto inRow = [&](int src, int dst) {
            int64_t o = 0;
            for(int j = 0; j < dst; ++j)
                o += m[src * kMaxRanks + j];
            return o;
        };
        auto outRow = [&](int src, int dst) {
            int64_t o = 0;
            for(int i = 0; i < src; ++i)
                o += m[i * kMaxRanks + dst];
            return o;
        };
        // where each relay sits in its via rank's relay buffer
        std::vector<int64_t> relay_off(plan.relays.size());
        int64_t used[kMaxRanks] = {};
        for(size_t r = 0; r < plan.relays.size(); ++r)
        {
            relay_off[r] = used[plan.relays[r].via];
            used[plan.relays[r].via] += plan.relays[r].rows * row_bytes;
        }

        A2avArgs a{};
        int np = 0, nq = 0, blocks_of[kMaxRanks];
        last_.clear();
        for(int d = 1; d <= n_; ++d)
        {
            const int peer  = (rank_ + d) % n_;
            const int first = np;
            uint32_t chunks = 0;
            int64_t rows = 0, relayed = 0;
            auto add = [&](const char* src, char* dst, int64_t piece_rows, int wait, int notify, int notify_rank) {
                if(piece_rows <= 0)
                    return;
                const uint64_t bytes = piece_rows * row_bytes;
                a.pieces[np++]       = {src, dst, bytes, chunks, (int16_t)wait, (int16_t)notify, notify_rank};
                chunks += (uint32_t)((bytes + chunk_ - 1) / chunk_);
                rows += piece_rows;
                relayed += wait >= 0 || notify >= 0 ? piece_rows : 0;
            };
            for(size_t r = 0; r < plan.relays.size(); ++r)
                if(const Relay& x = plan.relays[r]; x.via == rank_ && x.src == peer)
                    add(in[peer] + (inRow(peer, x.dst) + x.off) * row_bytes,
                        toPtr<char>(relay_bufs_[rank_]) + relay_off[r], x.rows, -1, (int)r, x.dst);
            add(in[peer] + inRow(peer, rank_) * row_bytes, out + outRow(peer, rank_) * row_bytes,
                plan.direct[peer][rank_], -1, -1, 0);
            for(size_t r = 0; r < plan.relays.size(); ++r)
                if(const Relay& x = plan.relays[r]; x.via == peer && x.dst == rank_)
                    add(toPtr<char>(relay_bufs_[peer]) + relay_off[r],
                        out + (outRow(x.src, rank_) + x.off) * row_bytes, x.rows, (int)r, -1, 0);
            if(chunks == 0)
                continue;
            a.queues[nq]    = {(uint32_t)first, (uint32_t)np, chunks, (uint32_t)peer};
            blocks_of[nq++] = peer == rank_ ? self_groups_ : groups_;
            last_.push_back({peer, rows, relayed});
        }
        if(nq == 0) // nothing to receive: only join the barriers
        {
            a.queues[0]    = {0, 0, 0, (uint32_t)rank_};
            blocks_of[0]   = 1;
            nq             = 1;
        }
        // interleave the queues over the grid, so each one spreads over the XCDs
        int blocks = 0;
        for(int round = 0, added = 1; added; ++round)
        {
            added = 0;
            for(int q = 0; q < nq && blocks < kA2avMaxBlocks; ++q)
                if(round < blocks_of[q])
                    a.block_queue[blocks++] = (uint8_t)q, added = 1;
        }
        a.sg          = sg_;
        a.counters    = counters_;
        a.epoch       = epoch;
        a.chunk_bytes = chunk_;
        a.num_queues  = nq;
        a.helpers     = helpers_;
        a.rank        = rank_;
        a.ngpus       = n_;
        a2avSimplePullRelay<<<blocks, kA2avThreads, 0, stream>>>(a);
        checkLaunch();
    }

    int rank_, n_;
    A2avSignals sg_;
    std::vector<int64_t> relay_bufs_;
    A2avCounters* counters_;
    int64_t relay_bytes_, relay_unit_;
    bool relay_;
    int groups_, self_groups_, helpers_;
    int64_t chunk_;
    Board* board_ = nullptr;
    uint64_t seq_ = 0;
    std::map<std::pair<RowMatrix, int64_t>, RelayPlan> plans_;
    std::map<std::pair<uint64_t, uint64_t>, hipIpcMemHandle_t> handles_;          // own allocations
    std::map<std::pair<int, uint64_t>, std::pair<uint64_t, void*>> inputs_;       // (rank, base) -> (id, mapping)
    std::vector<std::array<int64_t, 3>> last_;
};

// (direct rows [n][n], [(src, dst, via, first row, rows)], rows on the fullest link)
auto plan(const std::vector<std::vector<int64_t>>& rows, int64_t unit, int64_t via_rows)
{
    const int n = (int)rows.size();
    if(n < 1 || n > kPlanRanks)
        throw std::invalid_argument("plan: 1 to 8 ranks");
    RowMatrix m{};
    for(int i = 0; i < n; ++i)
        for(int j = 0; j < n; ++j)
            m[i * kPlanRanks + j] = rows[i].at(j);
    const RelayPlan p = planRelays(m, n, unit, true, via_rows);
    std::vector<std::vector<int64_t>> direct(n);
    for(int i = 0; i < n; ++i)
        direct[i].assign(p.direct[i], p.direct[i] + n);
    std::vector<std::tuple<int, int, int, int64_t, int64_t>> relays;
    for(const Relay& r : p.relays)
        relays.emplace_back(r.src, r.dst, r.via, r.off, r.rows);
    return std::make_tuple(direct, relays, p.max_link);
}

} // namespace

CK_MODULE(m)
{
    m.def("scratch_spec", &scratchSpec);
    m.def("plan", &plan, py::arg("rows"), py::arg("unit"), py::arg("via_rows") = int64_t(1) << 40);
    m.def("unlink", [](const std::string& shm) { shm_unlink(shm.c_str()); });
    py::class_<RelayExchange>(m, "RelayExchange")
        .def(py::init<const std::string&, bool, int, int, const std::vector<int64_t>&, const std::vector<int64_t>&,
                      int64_t, int64_t, int64_t, bool, int, int, int, int>())
        // waits for the peers' calls: let other Python threads run
        .def("launch", &RelayExchange::launch, py::call_guard<py::gil_scoped_release>())
        .def("last_times", &RelayExchange::lastTimes)
        .def("close", &RelayExchange::close);
}
