# Accelerator Team 2: MNIST CNN Accelerator

Fixed-function SystemVerilog accelerator for a small MNIST CNN, connected to the RV32 out-of-order processor through `csr_accelerator_if`. The final architecture uses a 75-multiplier convolution array, fused max pooling, weight prefetching, and a 15-multiplier fully connected engine.

## Contributions and attribution

- **Accelerator Team 2:** Accelerator RTL, internal memory architecture, scheduling and control, Python reference model, additional test vectors, verification infrastructure, and integration testbenches.
- **Course staff:** Shared packages, interfaces, external CNN memory model, official testbench, and golden test vectors (`common/`, `tb/tb_accelerator.sv`, `tb/vectors/`) from the upstream course repository [nader-sehat/UCLA-ECE-180DA-DW-2026](https://github.com/nader-sehat/UCLA-ECE-180DA-DW-2026/tree/main/OoOFinalProject-Files).
- **Backend team:** Processor backend RTL in `backend/`, included for integration testing.
- **Memory team:** Memory subsystem RTL in `memory/`, included for integration testing.

The accelerator can be compiled and verified independently of the processor backend and memory subsystem.

## Quick start

### Dependencies

The accelerator regression suite was successfully compiled and tested using the following environment:

| Tool | Tested version | Purpose |
|---|---|---|
| Verilator | 5.052 | SystemVerilog compilation, simulation, assertions, and lint |
| GNU Make | 3.81 | Build and test automation |
| Apple Clang | 16.0.0 | C++ compilation of Verilator-generated models |
| Python | 3.13.3 | Reference model and test vector utilities |

A C++20-capable compiler is required for the generated simulation models. The Python reference model uses only the standard library. Regenerating the waveform PNG figures requires Matplotlib (tested separately with 3.9.2).

The standard accelerator regression suite requires no external datasets, trained checkpoints, or proprietary simulation tools. All required RTL, testbenches, and test vectors are included in this repository.

The optional [MNIST training and demo workflow](../mnist-model/README.md) requires a separate dataset and locally generated model files. After training with the documented `--out runs/retrain` command, use `--run runs/retrain` in both demo commands. The repository excludes the original checkpoint and exports.

### Build and simulation

Run the following commands from `OoOFinalProject-Files/`.

```bash
make model             # reference model vs. golden vectors (all should be ok)
make sim               # tb_team on the full accelerator, async external memory
make sim-sync          # same, cnn_ext_mem REGISTERED_READ=1
make sim-stall         # same checks with random source stalls, both memory modes
make sim BRINGUP=4     # final readback checks p2 (ACT_B) instead of RES; all layer streams still checked
make sim-course-local  # the course tb_accelerator.sv, with local helpers and course vectors
make sim-core          # the core's CSR program through a model of the backend CSR unit
make sim-backend       # the same program through the backend group's real backend_top (backend/), both memory modes
make sim-system        # accelerator + real backend + LSU + L1/L2 caches + test RAM
make wave VEC=v2_random  # one job: VCD in build/wave/ plus a per-phase cycle log
make sim-pe            # standalone legacy single-PE arithmetic and control checks
make sim-fc            # 15-multiplier FC: random arithmetic, prefetch gaps and reset recovery
make sim-window        # row buffers and window-register checks
make sim-tree          # reduction-tree arithmetic and pipeline checks
make sim-array         # 75-multiplier array and channel-accumulation checks
make sim-pool          # fused 2x2 pooling against golden a1->p1 and a2->p2
make lint              # lint the top level
```

### Recommended verification sequence

For a clean reproduction of the primary results, run:

```bash
make clean
make model
make sim
make sim-sync
make sim-stall
make sim-course-local
make sim-backend
make sim-system
```

Expected results:

| Target | Expected result |
|---|---|
| `make model` | All six course vectors match the Python reference model |
| `make sim` | `TB_TEAM PASS (27 checks)` |
| `make sim-sync` | `TB_TEAM PASS (27 checks)` |
| `make sim-stall` | `TB_TEAM PASS (27 checks)` in both memory modes |
| `make sim-course-local` | `ACCEL PASS` |
| `make sim-backend` | `TB_BACKEND_INTEGRATION PASS (12 checks, 1963 instructions retired)` in both memory modes |
| `make sim-system` | `TB_BACKEND_INTEGRATION PASS (17 checks, 1971 instructions retired)` |

Under the no-stall configuration, each of the six official course vectors completes in 1,185 testbench cycles. To reproduce the per-phase cycle breakdown and generate a VCD waveform, run:

```bash
make wave VEC=v2_random
```

`python3 tools/wave_png.py build/wave/v2_random.vcd docs/figures` redraws the timing diagrams in `docs/figures/` from a `make wave` dump.

## Results (75-PE design)

One inference takes **1,185 cycles**, counted by the testbench from raising `activate` to seeing `done` (the 3-PE prototype took 25,480 by the same count, so 21.5x fewer), the same for every vector. The controller's busy counter (`dbg_cycles_o`) reads 1,183 when `done` rises: it skips the edge that leaves IDLE, and the testbench sees `done` one edge after it rises.

Weight loading is hidden behind streaming: the Conv1 weights (75) load into their own bank while the first image pixels stream in (they are ready long before pixel 116 completes the first window), and the Conv2 weights (225) are prefetched during Conv1. The FC loader then uses the released WGT port to prefetch all 480 FC bytes into five banks of 32 x 24 bits, finishing before Conv1 ends. Five neuron lanes each multiply the same three activation bytes by their own weights, processing neurons 0-4 then 5-9 in 32 issue cycles. Products are registered before reduction/accumulation, and completed logits drain in order through the single RES port. The previous scalar-FC design took 1,628 cycles with convolution prefetch, or 1,932 without it. The 15-multiplier FC reduces total cycles by 443 (27.2%) from 1,628; these are RTL cycle measurements, not synthesized timing or resource results.

| Phase | Cycles |
|---|---|
| Setup: config check, PARAM preload | 42 |
| Conv1 stream + fused pool1 (784 pixels) | 795 |
| Conv2 stream + fused pool2 (144 words, 3 lanes per window) | 283 |
| p2 copy into ACT_B | 16 |
| FC + argmax (32 issues, pipeline and serialized writes) | 42 |
| Engine handoffs (4), MAGIC write (1) | 5 |
| Testbench only: leaving IDLE, seeing `done` | 2 |

`tb_team` passes 27/27 checks in `sim`, `sim-sync` and `sim-stall`: all six course vectors; a1, p1, a2 and p2 checked as they are produced; a2/p2 readback in the course layout; repeated jobs; bad length, offset, MAGIC and version; error recovery; reset mid-job and mid-pooling; CSR fields changed mid-job; a one-cycle activate pulse; back-to-back debug reads over 24-bit words; and our own vectors in `tb/vectors_team/` (argmax ties, an unaligned image offset). Three additional resets target the final FC-prefetch return, FC computation and logit serialization, followed by changed-weight recovery jobs. Assertions check WGT ownership/order, completion of all 480 FC reads before Conv1 ends, and exactly 32 FC issues and 11 RES writes. `make sim-fc` independently checks scalar golden logits across 35 jobs at each of one- and two-cycle activation latency, including full-range biases, signed extremes, overflow, all-negative ties, gapped prefetch, early compute start and reset recovery.

## Memory layout

ACT_A and ACT_B hold one 24-bit word per pixel, lane *c* = channel *c*, so HWC byte *b* is word *b*/3, lane *b*%3. Conv1 writes p1 to ACT_B (a1 is never stored). Conv2 writes a2 to ACT_A and buffers p2; after Conv2 drains, p2 is copied over ACT_B words 0-15 and FC reads it there. After a job, a2 is in ACT_A and p2 in ACT_B, where the course testbench checks them. The debug port keeps byte addressing: word = (*a* x 683) >> 11, exact for 0-2047, with ACT_B addresses masked to 9 bits first.

## Layout

| Path | Contents |
|---|---|
| `rtl/accelerator_top.sv` | Top level: ports required by the course testbench, internal memories, port routing |
| `rtl/acc_controller.sv` | CSR handshake, config checks, PARAM preload, layer sequencing |
| `rtl/acc_conv75.sv` | 75-PE convolution engine: background weight loader (Conv1 bank, Conv2 prefetch), source reads, Conv2 lane slicing, fused pooling, a2/p1/p2 writes |
| `rtl/acc_window.sv` | Row buffers and 5x5 window generator (Conv1: 28x28 bytes; Conv2: 12x12 24-bit words) |
| `rtl/acc_tree.sv` | Five-stage signed 25-product reduction tree |
| `rtl/acc_conv_array.sv` | 75 multipliers, three reduction trees, channel accumulation, bias and requantization |
| `rtl/acc_pool2x2.sv` | Raster-order 2x2 max pooling for three channels (row buffer plus `acc_pool` lanes) |
| `rtl/acc_pool.sv` | One max-pool lane: running maximum with clear |
| `rtl/acc_fc.sv` | Five 3-multiplier neuron lanes, 480-byte banked prefetch, serialized logits and signed argmax (42 cycles) |
| `rtl/pe/` | Bias-initialized MAC PE with shift, ReLU and saturation in one clamp |
| `rtl/acc_ram.sv` | Block-RAM-style memory with a debug read port |
| `rtl/acc_internal_pkg.sv` | Internal types, packed-word constants, byte-to-word helpers, requant |
| `rtl/stubs/` | Local CNN package alias and memory and debug interfaces |
| `tb/tb_team.sv` | Our testbench (mirrors the course `tb_accelerator.sv` checks) |
| `tb/tb_fc.sv` | Independent FC arithmetic, prefetch, latency and reset tests |
| `tb/tb_window.sv` | Window contents, valid timing, input pauses, restart and reset checks |
| `tb/tb_tree.sv` | Reduction arithmetic, pipeline timing, channel flags and flush checks |
| `tb/tb_conv_array.sv` | Conv1/Conv2 arithmetic, requantization, pipeline timing, input bubbles and flush checks |
| `tb/tb_pool2x2.sv` | Fused pooling against golden p1/p2 with random input gaps |
| `tb/tb_core_model.sv` | Core CSR program -> CSR unit model -> accelerator (integration progress) |
| `tb/course_local/` | Local comparison tasks and a golden model that loads the supplied layer vectors |
| `tb/vectors_team/` | Our vectors: `fc_tie_3_7`, `fc_tie_8_9`, `rand_off_123` (made with `cnn_ref.py gen`) |
| `tb/tb_backend_integration.sv` | Processor backend and memory subsystem integration tests |
| `tb/system_test_ram.sv` | Test RAM used by the system integration testbench |
| `model/cnn_ref.py` | Bit-exact Python reference model: `check`, `gen` (incl. `--fc-tie`), `trace` |
| `tools/wave_png.py` | Timing diagrams from a `make wave` VCD |
| `backend/` | Backend team RTL used by the backend and system integration tests |
| `memory/` | Memory team RTL, including the LSU, L1 and L2 caches, and memory subsystem controller |
| `docs/accelerator-architecture-75pe.png` | Final accelerator architecture diagram |
| `docs/figures/` | Timing diagrams generated from RTL simulation waveforms |

## Engine contract

Each engine (`acc_conv75`, `acc_fc`) gets a one-cycle `start_i` pulse and pulses `done_o` when its last write is done. Every read port has exactly **one cycle of latency**: the address driven in cycle *t* returns data in cycle *t+1*. Configuration is stable for the whole job.

Inside `acc_conv75`, the window generator, reduction tree, convolution array and pooling use streaming valid signals rather than a done pulse, with no output backpressure; a stall only stops new source reads. For the array, bias and shift must remain stable for the layer, including pipeline drain; input-channel slices for each spatial position must arrive in order without interleaving other positions. A final input-channel slice sampled at edge *n* produces a valid output vector after edge *n+6*.

## Known limitations and verification scope

- **Fixed network architecture:** The accelerator implements the course-specified MNIST CNN with fixed layer dimensions, tensor layouts, and integer arithmetic. Weights, biases, and quantization shifts are runtime parameters. Arbitrary network topologies are unsupported.
- **Memory timing:** The accelerator supports the asynchronous and registered external memory configurations exercised by the supplied memory model. Arbitrary variable-latency memory responses are not supported.
- **Streaming flow control:** The convolution pipeline supports source-side stalls. Downstream stages consume valid outputs without backpressure. The stall regression tests randomized source pauses.
- **Course testbench dependencies** — The upstream course testbench references packages, interfaces, and verification helpers that are absent from the public course repository. We provide local implementations in `rtl/stubs/` and `tb/course_local/` to enable standalone compilation and verification. The unmodified course testbench passes using these implementations and the official golden test vectors through `make sim-course-local`.
- **Processor integration:** Integration tests exercise the accelerator with the backend team's RTL and, in `sim-system`, the memory team's LSU and cache hierarchy. The testbench supplies processor instructions and test RAM. A complete processor boot and application-level execution have not been verified.
- **Performance measurements:** Reported cycle counts come from RTL simulation. The 1,185-cycle result measures a single no-stall accelerator inference from activation to observed completion. It excludes processor-side setup and system-level data movement. Clock frequency, physical area, power consumption, and post-synthesis timing have not been established.
- **Lint:** The top-level Verilator lint target completes with nonfatal warnings, including unused signals, undriven interface signals, and synchronous/asynchronous reset usage.
