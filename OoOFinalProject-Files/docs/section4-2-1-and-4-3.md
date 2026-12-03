### Job control and weight scheduling

The controller runs each job through the states in Figure 3. When activate rises in IDLE, it captures memory_location and length, so later CSR writes cannot change a running job. CHECK then clears the completion marker in RES[11] and rejects a length other than 784 or an image that would overrun IMG. The controller reads PARAM words 0–19 into registers, two cycles per word: the magic and version words, the two shift amounts, and all 16 biases. PCHECK then rejects a wrong magic word or version. With the two check cycles, setup takes 42 cycles, matching the measured breakdown in Section 5.

Each layer then runs from a one-cycle start pulse to a one-cycle engine_done pulse: Conv1 with Pool1, Conv2 with Pool2 and the P2 copy, and FC with argmax. After FC writes the prediction, the controller writes the completion marker 0x434E4E01 to RES[11] and enters DONE, where done stays high until the backend lowers activate, so a held activate cannot restart the job. A failed CHECK or PCHECK goes straight to DONE with error set, which stays set until the next job is accepted, leaving no valid completion marker in RES[11].

Reset returns the controller to IDLE with done and error low, empties the convolution, array, and FC pipelines, and clears the weight-ready flags. Because every job reloads its weights, no job after a reset or a weight change uses stale coefficients. The activation buffers are not cleared, which is harmless because each layer writes every location before the next layer reads it, as described under fused pooling below.

Because WGT delivers only one byte per cycle, weights are loaded ahead of the layer that uses them. IMG and WGT are separate ports, so the convolution weight loader reads the 75 Conv1 weights while the first image rows stream into the line buffers. If the Conv1 weights are not ready when the first 5×5 window is complete, the engine pauses until they are. While Conv1 runs, the loader fetches the Conv2 weights, and once it releases WGT, the FC engine fetches its 480 weights into five banks. In the unstalled v2_random run, none of this causes a wait: the Conv1 weights arrive 42 cycles before the first window, and both later prefetches finish before Conv1 ends, the FC weights with 12 cycles to spare.

## Representative Execution Scenarios

### CSR launch through completion

A program configures each job with three CSR writes (Listing 1 in Section 7): the image offset to MEMORY_LOCATION, 784 to LENGTH, and 1 to the control CSR. The backend raises activate only after that last write retires, so only a committed instruction can start a job. The controller then captures and checks the configuration and loads PARAM. Conv1 streams the image from IMG, and Pool1 writes P1 to ACT_B. After Conv2 (below), P2 is copied into ACT_B, the FC engine writes the ten logits to RES[0–9] and the predicted digit to RES[10], and the controller writes the completion marker and asserts done (Figures 7 and 8). Meanwhile, the program polls the control CSR's busy and sticky-error bits until the job finishes. The testbench then reads the predicted digit through the debug port, which stands in for a result CSR not yet agreed with the backend team.

### Conv2 issue across three channel slices

Each Conv2 window covers three input channels, but the array multiplies one 5×5 channel slice per cycle. As Table 5 and Figure 6 show, after reading the P1 word that completes window k, the engine pauses reads for two cycles, holding the window while the array consumes channels 0, 1 and 2 on consecutive cycles. Each A2 pixel reaches ACT_A seven cycles after its last slice: one cycle for the multipliers, five for the reduction tree, and one to accumulate, shift and saturate. In the v2_random run, adjacent windows therefore finish three cycles apart. At the start of each row, four P1 words refill the window without issuing a slice, which produces the longer gap in Figure 6.

| Issue cycle | Array input | Control & accumulation |
| :- | :- | :- |
| t | Window k, channel 0 | First. Begin the sum from the bias. |
| t + 1 | Window k, channel 1 | Add the second channel contribution. |
| t + 2 | Window k, channel 2 | Last. Complete the sum and emit A2. |
| t + 3 | Window k + 1, channel 0 | Begin the next output pixel. |

Table 5. Conv2 issue for adjacent valid windows in an unstalled row.

[Figure 6: docs/figures/wave_conv2_slices.png]

Figure 6. Conv2 timing for v2_random. Each window takes three consecutive cycles, one per input channel, and its A2 pixel is written seven cycles after the last.

### Stalls, invalid jobs, resets and ties

A test-only stall input blocks the convolution engine's next IMG or ACT_B read request. Reads already issued still return, and the window holds without losing or repeating work. With reads blocked about one cycle in four, jobs took 1,462 to 1,528 cycles instead of 1,185, and every layer still matched. PARAM, weight and FC reads are never stalled, and because cnn_mem_if has no ready or valid signals, a memory that delays or refuses a request is untested.

With an invalid length, CHECK sets error and moves to DONE in the next cycle, without reading PARAM or starting a layer. The backend poll then sees error set and busy clear, and the next valid job clears the error. After a reset partway through a job, the next job recomputes every layer from the start. Tied logits resolve to the lower digit because argmax updates only on a strictly larger score.
