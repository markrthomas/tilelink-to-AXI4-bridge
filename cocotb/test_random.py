"""Seeded random pyuvm entry point for TLUHToAXI4.

Runs ``RandomSeq`` (N random TL transactions, checked by the same
scoreboard as the directed suite).  Deterministic per seed:

    make uvm-rand SEED=<s> N=<n>

``SEED``/``N`` arrive as the ``UVM_RAND_SEED`` / ``UVM_RAND_N`` environment
variables (read in ``RandomSeq.body``).  This is the local driver for the
random UVM tier that the CI + Railway swarm will sweep.
"""

import cocotb

from tb.tl_uh import run_scenario, RandomSeq


@cocotb.test()
async def test_random(dut):
    """N seeded-random TL transactions against the scoreboard."""
    await run_scenario(dut, RandomSeq)
