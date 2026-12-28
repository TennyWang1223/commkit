"""gfx9 all_to_all_v kernels (csrc/gfx9/kernel/all_to_all_v/)."""

from __future__ import annotations

import uuid

import torch

from ...registry import register
from ..base import PACK_BYTES, AllToAllVOp, MiB

FAMILY = "gfx9"


@register(FAMILY, "all_to_all_v", "simple_pull_relay")
class SimplePullRelay(AllToAllVOp):
    """Every rank pulls its blocks straight out of the peers' inputs; part of
    the fullest pair's rows goes through a third GPU's relay buffer.

    max_bytes     relay buffer per rank; the planner never relays more
    relay         False: direct links only
    groups        workgroups (256 threads) per incoming link
    self_groups   workgroups on the rank's own block, None: 4 at TP8, else 8
    helpers       a queue with fewer workgroups than this accepts helpers
    chunk         bytes a workgroup claims at a time
    relay_unit    bytes the planner moves at a time

    Not capturable into a graph: each call plans on the host. The input must
    be exportable over hipIpc (any allocation of PyTorch's default caching
    allocator; not expandable segments)."""

    mode = "pull"  # in place: unlike a PullOp there is no staging buffer
    default_max_bytes = 256 * MiB

    def __init__(self, ctx, max_bytes=None, relay=True, groups=16, self_groups=None, helpers=16,
                 chunk=512 << 10, relay_unit=1792 << 10):
        if self_groups is None:
            self_groups = 4 if ctx.world_size == 8 else 8
        if min(groups, self_groups, chunk, relay_unit) < 1 or helpers < 0:
            raise ValueError("groups, self_groups, chunk and relay_unit must be positive, helpers >= 0")
        if groups * (ctx.world_size - 1) + self_groups > 512:
            raise ValueError("at most 512 workgroups: groups * (world size - 1) + self_groups")
        if chunk % (256 * PACK_BYTES):
            raise ValueError("chunk must be a multiple of 4096 bytes")
        self._cfg = (int(relay_unit), bool(relay), groups, self_groups, helpers, chunk)
        super().__init__(ctx, max_bytes)

    def _setup(self):
        # rank 0 creates the host shared memory, the others open it, then the
        # name goes away
        shm = self.ctx.all_gather_object(f"/commkit_{uuid.uuid4().hex}")[0]
        args = (self.rank, self.world_size, self.peers("signal"), self.peers("relay"), self.ptr("counters"),
                self.max_bytes, *self._cfg)
        if self.rank == 0:
            self.exchange = self.mod.RelayExchange(shm, True, *args)
        self.ctx.barrier()
        if self.rank != 0:
            self.exchange = self.mod.RelayExchange(shm, False, *args)
        self.ctx.barrier()
        if self.rank == 0:
            self.mod.unlink(shm)

    def check_input(self, x, row_bytes):
        self.check_multiple(row_bytes, PACK_BYTES, "bytes per row")
        if torch.cuda.is_current_stream_capturing():
            self.fail("cannot be captured into a graph", RuntimeError)

    def launch(self, x, out, send_rows, recv_rows, row_bytes):
        # an empty view may point past its allocation: nothing to export
        src = x.data_ptr() if x.numel() else 0
        self.exchange.launch(src, out.data_ptr(), send_rows, recv_rows, row_bytes, self.stream())

    def last_times(self):
        """Of the last call: (kernel us, [(peer, rows, relayed rows, us at
        which that link's queue ran empty)]). Waits for the device."""
        torch.cuda.synchronize(self.ctx.device)
        return self.exchange.last_times()

    def close(self):
        if not getattr(self, "_closed", True):
            torch.cuda.synchronize(self.ctx.device)
            self.ctx.barrier()
            self.exchange.close()
        super().close()
