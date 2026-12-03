# Backend RTL (backend group)

These files are the **backend group's** RTL, copied here **unmodified** so the
accelerator can be tested against the real CSR path. They are not ours: do not
edit them here. To pick up the backend group's changes, copy their latest
versions over these files and rerun `make sim-backend`.

| File | Role |
|---|---|
| `backend_top.sv` | Backend top: wires the units below to `frontend_backend_if`, `backend_memory_if` and `csr_accelerator_if` |
| `csr_implementation.sv` | CSR unit: `ACTIVATE` 0x7C0, `MEMORY_LOCATION` 0x7C1, `LENGTH` 0x7C2; drives `csr_accelerator_if` |
| `uiq.sv`, `uiq_pkg.sv` | Unified issue queue (CSR uops issue only at the ROB head) |
| `completion_arb.sv` | Two-channel completion arbiter (the CDB) |
| `prf.sv`, `ready_table.sv` | Physical register file and ready bits |
| `alu.sv`, `alu_implementation.sv` | ALUs |
| `branch_execution_unit.sv`, `branch_resolution.sv` | Branch unit |
| `memory_execution_unit.sv` | Holding register in front of the LSU |

They compile against the shared files in `common/` (`rv32_ooo_pkg.sv`,
`frontend_backend_if.sv`, `backend_memory_if.sv`, `csr_accelerator_if.sv`,
`accelerator_pkg.sv`).

## Integration test

`make sim-backend` builds `tb/tb_backend_integration.sv`: `backend_top` and our
`accelerator_top` share one `csr_accelerator_if`, and the bench plays the
frontend and ROB. Each instruction of the job program (`li`, `csrw`, `csrwi
0x7c0, 1`, then `csrr` polling) is dispatched as a renamed uop, issued by the
backend, completed on the CDB and retired, so the accelerator starts only when
the activate write retires. It runs in both external-memory modes.

The predicted digit is still read through `acc_debug_if`, because the
processor-visible result path is not agreed yet (issue #3).
