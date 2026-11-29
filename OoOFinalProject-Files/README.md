# Accelerator Team 2: MNIST CNN Accelerator

Fixed-function accelerator for a small MNIST CNN, attached to the RV32 out-of-order core through `csr_accelerator_if`. The course files (`common/`, `tb/tb_accelerator.sv`, `tb/vectors/`) come from upstream [nader-sehat/UCLA-ECE-180DA-DW-2026](https://github.com/nader-sehat/UCLA-ECE-180DA-DW-2026/tree/main/OoOFinalProject-Files); everything else in this directory is ours.

The design, the verified arithmetic, open questions and the CDR schedule are in [docs/cdr-plan.md](docs/cdr-plan.md).

## Quick start

Requires Verilator 5 (`brew install verilator`) and Python 3. Run from `OoOFinalProject-Files/`.

```bash
make model           # reference model vs. golden vectors (all should be ok)
make sim             # our testbench, async external memory
make sim-sync        # same, cnn_ext_mem REGISTERED_READ=1
make sim BRINGUP=4   # final readback checks pool2 (ACT_B) instead of RES; all layer writes still checked
make sim-pe          # single-PE arithmetic and control checks
make lint-pe         # strict standalone PE lint
make sim-window      # row buffers and window-register checks
make sim-tree        # reduction-tree arithmetic and pipeline checks
make sim-array       # 75-multiplier array and channel-accumulation checks
```

The full accelerator still uses the three-PE convolution engine. The window generator, reduction tree, and 75-multiplier array have standalone tests; the new array is not yet connected to the full inference path.

## Layout

| Path | Contents |
|---|---|
| `rtl/accelerator_top.sv` | Top level: ports required by the course testbench, internal memories, port routing |
| `rtl/acc_controller.sv` | CSR handshake, config checks, PARAM preload, layer sequencing |
| `rtl/acc_conv.sv` | Three output-channel PEs, weight preload and convolution address generation |
| `rtl/acc_window.sv` | Conv1 row buffers and 5x5 window generator |
| `rtl/acc_tree.sv` | Five-stage signed 25-product reduction tree |
| `rtl/acc_conv_array.sv` | Standalone 75-multiplier array, three reduction trees, channel accumulation, bias and requantization |
| `rtl/acc_pool_engine.sv` | Standalone unsigned 2x2 stride-2 max-pooling engine (3-PE prototype) |
| `rtl/acc_pool.sv` | One fused max-pool lane for the 75-PE design (not yet instantiated) |
| `rtl/acc_fc.sv` | Fully connected layer and signed argmax (one PE, about 485 cycles) |
| `rtl/pe/` | Bias-initialized MAC PE with shift, ReLU and saturation in one clamp |
| `rtl/acc_ram.sv` | Block-RAM-style memory with a debug read port |
| `rtl/acc_internal_pkg.sv` | Internal types and the requant function |
| `rtl/stubs/` | Stand-ins for course files the testbench needs but the repo does not ship yet |
| `tb/tb_team.sv` | Our testbench (mirrors the course `tb_accelerator.sv` checks) |
| `tb/tb_window.sv` | Window contents, valid timing, input pauses, restart and reset checks |
| `tb/tb_tree.sv` | Reduction arithmetic, pipeline timing, channel flags and flush checks |
| `tb/tb_conv_array.sv` | Conv1/Conv2 arithmetic, requantization, pipeline timing, input bubbles and flush checks |
| `model/cnn_ref.py` | Bit-exact Python reference model: `check`, `gen`, `trace` |

## Engine contract

Each integrated convolution, pooling and FC engine gets a one-cycle `start_i` pulse and pulses `done_o` when its last write is done. Every read port has exactly **one cycle of latency**: the address driven in cycle *t* returns data in cycle *t+1*. Configuration is stable for the whole job.

The window generator, reduction tree and convolution array use streaming valid signals rather than a done pulse. Their interfaces currently provide no output backpressure. For the array, bias and shift must remain stable for the layer, including pipeline drain; input-channel slices for each spatial position must arrive in order without interleaving other positions. A final input-channel slice sampled at edge *n* produces a valid output vector after edge *n+6*.
