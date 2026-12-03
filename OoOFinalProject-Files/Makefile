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
# Our extra vectors (argmax ties, unaligned offset), passed to every tb_team run.
TEAM_VECTORS := $(abspath tb/vectors_team)
STALL_SEED   ?= 44257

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
PE_RTL := rtl/pe/mac_unit.sv rtl/pe/accumulator.sv rtl/pe/pe_top.sv
# Everything accelerator_top needs, for every full-design build.
DUT_SRCS := $(PKGS) $(IFS) $(PE_RTL) $(RTL)

# The backend group's RTL (backend/, copied unmodified) for the integration
# bench, after the shared core package and interfaces it uses. The
# sim-backend command lists rv32_ooo_pkg and DUT_SRCS (which holds
# accelerator_pkg) before these, so every package is declared before use.
BACKEND := backend/uiq_pkg.sv \
           $(COMMON)/frontend_backend_if.sv $(COMMON)/backend_memory_if.sv \
           backend/alu.sv backend/alu_implementation.sv backend/branch_execution_unit.sv \
           backend/branch_resolution.sv backend/completion_arb.sv backend/csr_implementation.sv \
           backend/memory_execution_unit.sv backend/prf.sv backend/ready_table.sv \
           backend/uiq.sv backend/backend_top.sv

VFLAGS := --binary --timing --assert -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-PINCONNECTEMPTY \
          -Wno-UNUSEDPARAM -Wno-IMPORTSTAR -Wno-VARHIDDEN

# A vector's image offset, from its summary.txt (0 if none): $(VEC_OFFSET) <dir>
VEC_OFFSET = python3 -c 'import sys; sys.path.insert(0,"model"); from cnn_ref import vector_offset; print(vector_offset(sys.argv[1]))'

# Build and run tb_team: $(call tb_team,<build dir>,<verilator flags>,<plusargs>)
define tb_team
	@mkdir -p $(BUILD)/$(1)
	verilator $(VFLAGS) --top-module tb_team $(2) --Mdir $(BUILD)/$(1) \
	    $(DUT_SRCS) $(TB) -o Vtb
	$(BUILD)/$(1)/Vtb +vectors=$(VECTORS) $(3)
endef
TEAM_ARGS = +team_vectors=$(TEAM_VECTORS) +bringup=$(BRINGUP)

.PHONY: model sim sim-sync sim-stall sim-course-local sim-core sim-system sim-backend wave sim-pe sim-window sim-tree sim-array sim-pool lint lint-pe clean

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
	    offset=$$($(VEC_OFFSET) "$$dir"); \
	    $(BUILD)/pe/Vtb +vector="$$dir" +offset="$$offset" || exit $$?; \
	done

$(COMMON)/accelerator_pkg.sv:
	@echo "Course files not found at $(COURSE). Run make from OoOFinalProject-Files/." && exit 1

model: $(COMMON)/accelerator_pkg.sv
	python3 -I model/cnn_ref.py check $(VECTORS)/*/

sim: $(COMMON)/accelerator_pkg.sv
	$(call tb_team,async,-GSYNC=0,$(TEAM_ARGS))

sim-sync: $(COMMON)/accelerator_pkg.sv
	$(call tb_team,sync,-GSYNC=1,$(TEAM_ARGS))

# Pseudo-random stalls inside the conv engine, both memory modes.
sim-stall: $(COMMON)/accelerator_pkg.sv
	$(call tb_team,stall_async,-GSYNC=0 -GSTALL_SEED=$(STALL_SEED),$(TEAM_ARGS))
	$(call tb_team,stall_sync,-GSYNC=1 -GSTALL_SEED=$(STALL_SEED),$(TEAM_ARGS))

# The course testbench (tb/tb_accelerator.sv, unmodified) with local stand-ins
# for the two files the course has not released: tb/course_local/acc_check.svh
# and tb/course_local/cnn_golden_model.sv. Runs from tb/ because the bench
# uses relative vectors/ paths. It prints ACCEL FAIL without failing the
# simulator, so this target requires both exit 0 and the ACCEL PASS line.
# This is local evidence, not course acceptance.
sim-course-local: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/course
	verilator $(VFLAGS) --top-module tb_accelerator --Mdir $(BUILD)/course -Itb/course_local \
	    $(DUT_SRCS) $(COMMON)/cnn_ext_mem.sv \
	    tb/course_local/cnn_golden_model.sv tb/tb_accelerator.sv -o Vtb
	cd tb && ../$(BUILD)/course/Vtb > ../$(BUILD)/course/run.log; rc=$$?; \
	    cat ../$(BUILD)/course/run.log; \
	    test $$rc -eq 0 && grep -q '^ACCEL PASS' ../$(BUILD)/course/run.log

# Integration progress: the core's CSR program driving the accelerator through
# a behavioral model of the backend CSR unit (accelerator_pkg semantics).
sim-core: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/core
	verilator $(VFLAGS) -Wno-MULTIDRIVEN --top-module tb_core_model --Mdir $(BUILD)/core \
	    $(DUT_SRCS) $(COMMON)/cnn_ext_mem.sv tb/tb_core_model.sv -o Vtb
	$(BUILD)/core/Vtb +vectors=$(VECTORS)

# Integration: the backend group's backend_top and our accelerator_top on one
# csr_accelerator_if; the bench plays the frontend/ROB. Both memory modes.
# Packages come first (rv32_ooo_pkg, then accelerator_pkg via DUT_SRCS).
# The backend's unused-port and unused-signal warnings are silenced to keep
# the log readable.
BACKEND_VFLAGS := $(VFLAGS) -Wno-UNUSEDSIGNAL -Wno-UNDRIVEN
sim-backend: $(COMMON)/accelerator_pkg.sv
	@for s in 0 1; do \
	    mkdir -p $(BUILD)/backend$$s; \
	    verilator $(BACKEND_VFLAGS) --top-module tb_backend_integration -GSYNC=$$s \
	        --Mdir $(BUILD)/backend$$s $(COMMON)/rv32_ooo_pkg.sv $(DUT_SRCS) $(BACKEND) \
	        $(COMMON)/cnn_ext_mem.sv tb/tb_backend_integration.sv -o Vtb || exit $$?; \
	    $(BUILD)/backend$$s/Vtb +vectors=$(VECTORS) || exit $$?; \
	done

# Real backend, LSU and caches, with test RAM and the CNN vector banks.
MEMORY := $(COMMON)/data_memory_if.sv memory/mem_pkg.sv \
          memory/lsu.sv memory/l1_tree_plru.sv memory/l2_bip_lru.sv \
          memory/line_transfer.sv memory/l1_cache.sv memory/l2_cache.sv \
          memory/memory_subsystem_top.sv

sim-system: $(COMMON)/accelerator_pkg.sv
	@mkdir -p $(BUILD)/system
	verilator $(BACKEND_VFLAGS) +define+TB_SYSTEM_MEMORY --top-module tb_backend_integration \
	    -GSYNC=1 --Mdir $(BUILD)/system $(COMMON)/rv32_ooo_pkg.sv $(DUT_SRCS) $(BACKEND) \
	    $(MEMORY) $(COMMON)/cnn_ext_mem.sv tb/system_test_ram.sv tb/tb_backend_integration.sv -o Vtb
	$(BUILD)/system/Vtb +vectors=$(VECTORS)

# One job with a VCD for the waveform viewer, plus its per-phase cycle log.
# make wave VEC=v2_random  ->  build/wave/<VEC>.vcd
VEC ?= v2_random
wave: $(COMMON)/accelerator_pkg.sv
	$(call tb_team,wave,--trace --trace-structs -GSYNC=0,+only=$(VEC) +offset=$$($(VEC_OFFSET) $(VECTORS)/$(VEC)) +phases +trace=$(abspath $(BUILD))/wave/$(VEC).vcd)
	@echo "wrote $(BUILD)/wave/$(VEC).vcd"

lint: $(COMMON)/accelerator_pkg.sv
	verilator --lint-only -Wall -Wno-fatal -Wno-DECLFILENAME -Wno-IMPORTSTAR \
	    -Wno-UNUSEDPARAM --top-module accelerator_top $(DUT_SRCS)

clean:
	rm -rf $(BUILD)

# Standalone reduction tree (optional: TREE_ARGS=+seed=123).
sim-tree:
	@mkdir -p $(BUILD)/tree
	verilator $(VFLAGS) --top-module tb_tree --Mdir $(BUILD)/tree \
	    rtl/acc_tree.sv tb/tb_tree.sv -o Vtb
	$(BUILD)/tree/Vtb $(TREE_ARGS)

# Standalone 75-multiplier array (optional: ARRAY_ARGS=+seed=123).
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

# Five-lane FC arithmetic, prefetch gaps, early start and reset recovery.
.PHONY: sim-fc
sim-fc:
	@mkdir -p $(BUILD)/fc $(BUILD)/fc_lat2
	verilator $(VFLAGS) --top-module tb_fc --Mdir $(BUILD)/fc \
	    $(PKGS) rtl/acc_fc.sv tb/tb_fc.sv -o Vtb
	$(BUILD)/fc/Vtb
	verilator $(VFLAGS) --top-module tb_fc -GRD_LAT=2 --Mdir $(BUILD)/fc_lat2 \
	    $(PKGS) rtl/acc_fc.sv tb/tb_fc.sv -o Vtb
	$(BUILD)/fc_lat2/Vtb
