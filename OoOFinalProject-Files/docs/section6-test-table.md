## Test Plan and Results

Table 6 lists the tests, grouped by requirement. They cover normal inference, job-interface corner cases, stalls and resets, and the interfaces other teams use, and we confirmed that the checks fail when they should: flipping one bit in any of the five expected-output files for one vector made the main testbench fail at that value, and the backend testbench caught three injected RTL faults (starting before the CSR write retired, disabling CSR writeback, and letting a running job read a changed image location). All results come from commit f6af5a6, and cycle counts run from raising activate to the testbench seeing done. Software reading the predicted digit and an inference launched by a fetched program remain untested because they need work outside the accelerator (Section 7).

Table 6. Test plan and results.

| ID | Functionality | Inputs and conditions | Expected behavior | Observed behavior | Result |
| :- | :- | :- | :- | :- | :- |
| **Computation** | | | | | |
| T1 | Full inference | Six course vectors, all four configurations | Every layer, all ten logits and the digit match the golden files | All matched; 1,185 cycles per unstalled job | Pass |
| T2 | Datapath modules | Window, tree, multiplier array, pooling and FC benches: signed extremes, saturation, random data and input gaps, mid-operation resets | Outputs match an independent model | All matched, including 4,176 windows and 35 FC jobs | Pass |
| T3 | Tied logits | Two team vectors with ties between 3 and 7, and 8 and 9 | The lower digit wins | Digits 3 and 8 | Pass |
| **Job control** | | | | | |
| T4 | Completion handshake | Activate held 20 cycles after done; a one-cycle activate pulse | Done holds until activate drops; one job per activation | As expected | Pass |
| T5 | Configuration changed mid-job | Location and length overwritten 300 cycles into a job | The job keeps its original configuration | Results matched | Pass |
| T6 | Invalid configuration | Bad length, offset past the end of IMG, wrong magic word, wrong version | Done and error assert; the next valid job clears the error | All four flagged; later jobs correct | Pass |
| T7 | Image placement | Second image slot (0x400) and an unaligned offset (0x123) | Every layer matches the golden files | All matched | Pass |
| **Robustness** | | | | | |
| T8 | Stalled source reads | IMG and ACT_B reads blocked about one cycle in four, both memory modes | Same results, later completion | 1,462–1,528 cycles; all matched | Pass |
| T9 | Reset recovery | Reset at five points from Conv1 to the FC result writes | Outputs clear; the next job is correct | All five recovered | Pass |
| T10 | Debug port | 144 back-to-back reads of ACT_A, ACT_B and RES; addresses above 511 | Correct byte each cycle; high addresses alias as documented | All matched | Pass |
| **Course bench and integration** | | | | | |
| T11 | Course testbench | Unmodified `tb_accelerator.sv` with team stand-ins for its unreleased helper files | ACCEL PASS | ACCEL PASS | Pass (local) |
| T12 | CSR launch through the backend | Backend team's RTL; nine jobs without a reset, including a bad length and mid-job CSR writes | Activate rises only after the CSR write retires; results correct | 12/12 checks in both memory modes | Pass |
| T13 | CPU memory access during inference | Loads and stores through the LSU, L1 and L2, then the T12 program | Correct load data; inference unaffected | 17/17 checks | Pass |

### Coverage limits

- **Stalls (T8):** the test blocks the convolution engine's reads from IMG and ACT_B. It does not stall PARAM reads, FC activation reads or weight reads at the system level. The FC module test (T2) covers gaps in FC weight loading. `cnn_mem_if` has no ready or valid signals, so the accelerator has not been tested against a memory that can refuse or delay a request.
- **Window generator (T2):** the module test covers only the 28 × 28 Conv1 size. The 12 × 12 Conv2 size is covered by T1.
- **Random stalls and pooling gaps (T2, T8):** each was run with one seed.
- **Backend (T12, T13):** no branches are dispatched, so squashing a pending launch after a misprediction is untested.
- **Timing and area:** the design has not been synthesized, so these results establish function and cycle counts only.

### Commands

| Tests | Command |
| :- | :- |
| T1, T3–T10 | `make sim`, `make sim-sync`, `make sim-stall` |
| T2 | `make sim-window`, `make sim-tree`, `make sim-array`, `make sim-pool`, `make sim-fc` |
| T11 | `make sim-course-local` |
| T12 | `make sim-backend` |
| T13 | `make sim-system` |
