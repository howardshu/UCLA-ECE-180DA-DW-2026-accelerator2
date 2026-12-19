# Single processing element

Implements the bias/feedback mux in slide 3 ("One PE") of the supplied deck.
The PDF specifies uint8 input, int8 weights and int32 biases/logits. Shift and
saturation follow `acc_internal_pkg::requant` and the course golden vectors.
The existing operand names `act_i` / `wgt_i` correspond to the diagram's
`value_i` / `weight_i`.

## Interface and timing

Default widths: unsigned 8-bit `act_i`, signed 8-bit `wgt_i`, signed 32-bit
`bias_i` and `sum_o`. `shift_i` is 5 bits at the default width.

On each rising edge, in priority order:

1. Active-low `rst_ni` resets the sum to zero (also asynchronously).
2. `clear_i` clears the sum to zero, even when `valid_i` is high.
3. With `valid_i`, update to `(first_mac_i ? bias_i : sum_o) + act_i*wgt_i`.
4. Otherwise hold the sum. A stalled `first_mac_i` does not load the bias.

Assert `first_mac_i` alongside the **first valid operand pair** for each output.
It replaces any previous sum, so consecutive dot products need no clear cycle.
Keep it asserted until that first pair is actually valid if memory stalls.
Bias only needs to be stable for the first accepted pair.

- `sum_o`: raw signed sum; use this for FC logits.
- `requant_o`: unsigned DATA_W-bit `clamp(sum_o >>> shift_i, 0, 2**DATA_W-1)`;
  use this for convolution/pooling. No rounding.

Outputs reflect the updated register immediately after the accepting edge
(and combinational propagation). There is no extra output register, done flag,
or operand ready signal. The caller counts 25 accepted pairs for conv1, 75 for
conv2, or 48 for FC, then captures the corresponding output before overwriting
it. Hold `shift_i` stable until that convolution output has been consumed.

Example: first pair `act=255, wgt=-2, bias=100, first_mac=1, valid=1`
produces `sum=-410`. Next pair `act=128, wgt=4, first_mac=0, valid=1`
produces `sum=102`. At shift 1, `requant_o=51`.
The clamp includes ReLU; there is no separate ReLU module or output.

Parameters propagate to every submodule. Supported widths require DATA_W >= 1,
ACC_W >= 2*DATA_W+1. The shift port has $clog2(ACC_W) bits.
Accumulator arithmetic wraps at ACC_W bits; only `requant_o` saturates.
A sufficiently extreme bias can overflow even when the products alone fit.

## Verification and integration

Run `make lint-pe` and `make sim-pe` from `OoOFinalProject-Files/`. The testbench
checks every cycle against integer arithmetic, directed reset/clear/stall/bias
and overflow cases, randomized controls, and a second DATA_W=4 / ACC_W=16 PE.
For every supplied vector it streams all conv1 and conv2 dot products and all
10 FC logits through the PE, comparing final outputs to golden files. Conv2
and FC use golden pooled inputs to isolate PE arithmetic from layer engines.

The standalone PE has no package dependencies. The earlier three-PE
prototype used this module and took 25,480 testbench cycles per inference.

The final accelerator uses a 75-multiplier convolution array with fused
pooling and a separate 15-multiplier FC engine. Run `make sim` and
`make sim-sync` from `OoOFinalProject-Files/` to reproduce the 1,185-cycle
no-stall result. See the [accelerator README](../../README.md) for the
full verification procedure.
