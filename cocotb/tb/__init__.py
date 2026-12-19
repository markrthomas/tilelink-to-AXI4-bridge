"""pyuvm testbench package for the TileLink → AXI/CHI bridges.

Each bridge variant has its own module (``tl_uh`` first; ``tl_ulite`` /
``tl_uc`` / ``tl_chi`` follow the same shape).  A module provides, for its
bridge: a TL sequence item, a TL driver (drives TL-A, collects TL-D), a
behavioral downstream responder (AXI or CHI) with a reference memory, an
independent scoreboard that re-derives every expected response from a TL-A
reference model, an env wiring them together, directed sequences, and a
base ``uvm_test``.  These replace the former hand-rolled cocotb coroutines
(``test_bridge.py`` etc.) check-for-check — no scoreboard was weakened.
"""
