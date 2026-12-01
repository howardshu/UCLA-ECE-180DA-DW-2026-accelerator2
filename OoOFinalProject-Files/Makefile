# Accelerator build and simulation (Verilator 5, --timing).
#
#   make model         check the Python reference model against the vectors
#   make sim           run tb_team (async external memory)
#   make sim-sync      run tb_team with cnn_ext_mem REGISTERED_READ=1
#   make sim BRINGUP=1 check only conv1 output (1..4 = a1, p1, a2, p2)
#   make lint          lint the RTL only (interface-port UNDRIVEN/UNUSED warnings are expected)
#
# Run from OoOFinalProject-Files/. The course files (common/, tb/) live
# alongside ours; sync the fork with upstream to pick up course updates.

COURSE      ?= .
COMMON      := $(COURSE)/common
VECTORS     := $(abspath $(COURSE)/tb/vectors)
BUILD       := build
BRINGUP     ?= 0

# Files the course testbench references but the course repo does not ship
# yet. Use the official copy as soon as it appears, else our stand-in.
pick = $(if $(wildcard $(COMMON)/$(1)),$(COMMON)/$(1),rtl/stubs/$(1))

PKGS := $(COMMON)/accelerator_pkg.sv \
        $(call pick,accelerator_cnn_pkg.sv) \
        rtl/acc_internal_pkg.sv
IFS  := $(COMMON)/csr_accelerator_if.sv \
        $(call pick,cnn_mem_if.sv) \
        $(call pick,acc_debug_if.sv)
# 75-PE design. The 3-PE engines (acc_conv.sv, acc_pool_engine.sv) stay in
# rtl/ for the cdr-scaffold fallback but are no longer built into the top.
RTL  := rtl/acc_ram.sv rtl/acc_controller.sv rtl/acc_window.sv rtl/acc_tree.sv \
        rtl/acc_conv_array.sv rtl/acc_pool.sv rtl/acc_pool2x2.sv rtl/acc_conv75.sv \
        rtl/acc_fc.sv rtl/accelerator_top.sv
TB   := $(COMMON)/cnn_ext_mem.sv tb/tb_team.sv

VFLAGS := --binary --timing --assert -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
          -Wno-UNUSEDPARAM -Wno-IMPORTSTAR -Wno-VARHIDDEN

.PHONY: model sim sim-sync sim-stall sim-course-local sim-core wave sim-pe sim-window sim-tree sim-array sim-pool lint lint-pe clean

PE_RTL := rtl/pe/mac_unit.sv rtl/pe/accumulator.sv rtl/pe/pe_top.sv

lint-pe:
	verilator --lint-only -Wall --top-module pe_top $(PE_RTL)

# Standalone Conv1 window-generator checks (optional: WINDOW_ARGS=+seed=123).
sim-window:
	@mkdir -p $(BUILD)/window
	verilator $(VFLAGS) --top-module tb_window --Mdir $(BUILD)/window \
	    rtl/acc_window.sv tb/tb_window.sv -o Vtb
	$(BUILD)/window/Vtb $(WINDOW_ARGS)

sim-pe:
	@mkdir -p $(BUILD)/pe
	verilator $(VFLAGS) --top-module tb_pe --Mdir $(BUILD)/pe \
	    $(PE_RTL) tb/tb_pe.sv -o Vtb
	@for dir in $(VECTORS)/*/; do \
	    offset=$$(python3 -c 'import sys; sys.path.insert(0,"model"); from cnn_ref import vector_offset; print(vector_offset(sys.argv[1]))' "$$dir"); \
	    $(BUILD)/pe/Vtb +vector="$$dir" +offset="$$offset" || exit $$?; \
	done

$(COMMON)/accelerator_pkg.sv:
	@echo "Course files not found at $(COURSE). Run make from OoOFinalProject-Files/." && exit 1

model: $(COMMON)/accelerator_pkg.sv
	python3 -I model/cnn_ref.py check $(VECTORS)/*/

sim: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/async
	verilator $(VFLAGS) --top-module tb_team -GSYNC=0 --Mdir $(BUILD)/async \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(TB) -o Vtb
	$(BUILD)/async/Vtb +vectors=$(VECTORS) +team_vectors=$(TEAM_VECTORS) +bringup=$(BRINGUP)

# Our extra vectors (argmax ties, unaligned offset), passed to every tb_team run.
TEAM_VECTORS := $(abspath tb/vectors_team)
STALL_SEED   ?= 44257

# Pseudo-random stalls inside the conv engine, both memory modes.
sim-stall: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/stall_async $(BUILD)/stall_sync
	verilator $(VFLAGS) --top-module tb_team -GSYNC=0 -GSTALL_SEED=$(STALL_SEED) --Mdir $(BUILD)/stall_async \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(TB) -o Vtb
	$(BUILD)/stall_async/Vtb +vectors=$(VECTORS) +team_vectors=$(TEAM_VECTORS) +bringup=$(BRINGUP)
	verilator $(VFLAGS) --top-module tb_team -GSYNC=1 -GSTALL_SEED=$(STALL_SEED) --Mdir $(BUILD)/stall_sync \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(TB) -o Vtb
	$(BUILD)/stall_sync/Vtb +vectors=$(VECTORS) +team_vectors=$(TEAM_VECTORS) +bringup=$(BRINGUP)

sim-sync: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/sync
	verilator $(VFLAGS) --top-module tb_team -GSYNC=1 --Mdir $(BUILD)/sync \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(TB) -o Vtb
	$(BUILD)/sync/Vtb +vectors=$(VECTORS) +team_vectors=$(TEAM_VECTORS) +bringup=$(BRINGUP)

# The course testbench (tb/tb_accelerator.sv, unmodified) with local stand-ins
# for the two files the course has not released: tb/course_local/acc_check.svh
# and tb/course_local/cnn_golden_model.sv. Runs from tb/ because the bench
# uses relative vectors/ paths. It prints ACCEL FAIL without failing the
# simulator, so this target requires both exit 0 and the ACCEL PASS line.
# This is local evidence, not course acceptance.
sim-course-local: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/course
	verilator $(VFLAGS) --top-module tb_accelerator --Mdir $(BUILD)/course -Itb/course_local \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(COMMON)/cnn_ext_mem.sv \
	    tb/course_local/cnn_golden_model.sv tb/tb_accelerator.sv -o Vtb
	cd tb && ../$(BUILD)/course/Vtb > ../$(BUILD)/course/run.log; rc=$$?; \
	    cat ../$(BUILD)/course/run.log; \
	    test $$rc -eq 0 && grep -q '^ACCEL PASS' ../$(BUILD)/course/run.log

# Integration progress: the core's CSR program driving the accelerator through
# a behavioral model of the backend CSR unit (accelerator_pkg semantics).
sim-core: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/core
	verilator $(VFLAGS) -Wno-MULTIDRIVEN --top-module tb_core_model --Mdir $(BUILD)/core \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(COMMON)/cnn_ext_mem.sv tb/tb_core_model.sv -o Vtb
	$(BUILD)/core/Vtb +vectors=$(VECTORS)

# One job with a VCD for the waveform viewer, plus its per-phase cycle log.
# make wave VEC=v2_random  ->  build/wave/<VEC>.vcd
VEC ?= v2_random
wave: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/wave
	verilator $(VFLAGS) --trace --trace-structs --top-module tb_team -GSYNC=0 --Mdir $(BUILD)/wave \
	    $(PKGS) $(IFS) $(PE_RTL) $(RTL) $(TB) -o Vtb
	$(BUILD)/wave/Vtb +vectors=$(VECTORS) +only=$(VEC) +phases +trace=$(abspath $(BUILD))/wave/$(VEC).vcd
	@echo "wrote $(BUILD)/wave/$(VEC).vcd"

lint: $(COMMON)/accelerator_pkg.sv
	verilator --lint-only -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-IMPORTSTAR \
	    -Wno-UNUSEDPARAM --top-module accelerator_top $(PKGS) $(IFS) $(PE_RTL) $(RTL)

clean:
	rm -rf $(BUILD)

# Standalone reduction tree (optional: TREE_ARGS=+seed=123).
sim-tree:
	@mkdir -p $(BUILD)/tree
	verilator $(VFLAGS) --top-module tb_tree --Mdir $(BUILD)/tree \
	    rtl/acc_tree.sv tb/tb_tree.sv -o Vtb
	$(BUILD)/tree/Vtb $(TREE_ARGS)

# Standalone array; not yet connected to accelerator_top.
# Optional: ARRAY_ARGS=+seed=123.
sim-array:
	@mkdir -p $(BUILD)/array
	verilator $(VFLAGS) --top-module tb_conv_array --Mdir $(BUILD)/array \
	    $(COMMON)/accelerator_pkg.sv \
	    $(call pick,accelerator_cnn_pkg.sv) \
	    rtl/acc_tree.sv rtl/acc_conv_array.sv tb/tb_conv_array.sv -o Vtb
	$(BUILD)/array/Vtb $(ARRAY_ARGS)

# Fused raster-order 2x2 pooling against golden a1->p1 and a2->p2
# (optional: POOL_ARGS=+seed=123).
sim-pool: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/pool
	verilator $(VFLAGS) --top-module tb_pool2x2 --Mdir $(BUILD)/pool \
	    $(COMMON)/accelerator_pkg.sv \
	    $(call pick,accelerator_cnn_pkg.sv) \
	    rtl/acc_pool.sv rtl/acc_pool2x2.sv tb/tb_pool2x2.sv -o Vtb
	$(BUILD)/pool/Vtb +vectors=$(VECTORS) $(POOL_ARGS)
