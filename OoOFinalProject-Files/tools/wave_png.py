#!/usr/bin/env python3
"""Render timing diagrams from a tb_team VCD (make wave) for slides/reports.

  python3 tools/wave_png.py build/wave/v2_random.vcd docs/figures

Writes one PNG per view below. Each view picks its time window from an event
in the trace (for example the first conv2 window), so the figures follow the
design if its timing changes. Times are shown in clock cycles from activate.
"""
import os
import re
import sys

import matplotlib
matplotlib.use('Agg')
import matplotlib.pyplot as plt  # noqa: E402

T = 'tb_team.'
D = 'tb_team.dut.'
C = 'tb_team.dut.u_conv.'

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..')


# ----- enum encodings, read from the RTL so the figures follow it -----------
def sv_enum(path, name, prefix):
    """{value: label} for `typedef enum ... {...} <name>;` in an SV file,
    with `prefix` dropped from each label (L_CONV1 -> CONV1)."""
    with open(os.path.join(ROOT, path)) as f:
        text = re.sub(r'//[^\n]*', '', f.read())
    m = re.search(r'typedef\s+enum[^{]*\{([^}]*)\}\s*' + name + r'\s*;', text)
    if not m:
        raise SystemExit(f'enum {name} not found in {path}')
    table, value = {}, 0
    for item in m.group(1).split(','):
        label, _, lit = (s.strip() for s in item.partition('='))
        if lit:   # 3'd4, 'h1f, or 7
            base, digits = re.fullmatch(r"(?:\d*'([dhbo]))?([0-9a-fA-F_]+)", lit).groups()
            value = int(digits.replace('_', ''), {'h': 16, 'b': 2, 'o': 8}.get(base, 10))
        table[value] = label[len(prefix):] if label.startswith(prefix) else label
        value += 1
    return table


LAYER = sv_enum('rtl/acc_internal_pkg.sv', 'layer_e', 'L_')
CSTATE = sv_enum('rtl/acc_conv75.sv', 'state_e', 'S_')
SEL = sv_enum('common/accelerator_pkg.sv', 'mem_sel_e', 'MEM_')


def code(table, label):
    return next(v for v, name in table.items() if name == label)


# ----- VCD reading -----------------------------------------------------------
def read_vcd(path, wanted):
    """Return {name: [(time, int_or_None), ...]} for the wanted full names."""
    ids, scope, out = {}, [], {}
    with open(path) as f:
        for line in f:
            tok = line.split()
            if not tok:
                continue
            if tok[0] == '$scope':
                scope.append(tok[2])
            elif tok[0] == '$upscope':
                scope.pop()
            elif tok[0] == '$var':
                name = '.'.join(scope[1:] + [tok[4]]) if scope and scope[0] == 'TOP' \
                    else '.'.join(scope + [tok[4]])
                if name in wanted:
                    ids.setdefault(tok[3], []).append(name)
            elif tok[0] == '$enddefinitions':
                break
        for n in wanted:
            out[n] = []
        t = 0
        for line in f:
            line = line.strip()
            if not line:
                continue
            c = line[0]
            if c == '#':
                t = int(line[1:])
            elif c in '01xzXZ' and len(line) > 1 and line[1:] in ids:
                v = None if c in 'xzXZ' else int(c)
                for n in ids[line[1:]]:
                    out[n].append((t, v))
            elif c == 'b':
                val, code = line[1:].split()
                if code in ids:
                    v = None if any(ch in 'xzXZ' for ch in val) else int(val, 2)
                    for n in ids[code]:
                        out[n].append((t, v))
    missing = [n for n in wanted if not out[n]]
    if missing:
        raise SystemExit(f'signals not found in VCD: {missing}')
    return out


def value_at(changes, t):
    v = None
    for ct, cv in changes:
        if ct > t:
            break
        v = cv
    return v


def first_time(changes, pred, after=0):
    for ct, cv in changes:
        if ct >= after and cv is not None and pred(cv):
            return ct
    raise SystemExit('event not found')


# ----- drawing ---------------------------------------------------------------
def draw(view, sig, period, t0_job, outdir):
    t_lo, t_hi = view['window']
    rows = view['signals']
    fig_h = 0.42 * len(rows) + 0.9
    fig, ax = plt.subplots(figsize=(view.get('width', 11), fig_h), dpi=160)
    n = len(rows)
    # How many label characters fit in one clock cycle at this figure width
    # (7 pt monospace is about 0.06 in per character).
    cycles = (t_hi - t_lo) / period
    cpc = view.get('width', 11) * 0.82 / cycles / 0.06
    for i, row in enumerate(rows):
        label, name = row[0], row[1]
        fmt = row[2] if len(row) > 2 else None
        y = n - 1 - i
        ch = sig[name]
        pts = [(t_lo, value_at(ch, t_lo))] + [(t, v) for t, v in ch if t_lo < t < t_hi]
        pts.append((t_hi, pts[-1][1]))
        is_bit = fmt is None
        for (ta, va), (tb, _) in zip(pts, pts[1:]):
            xa, xb = (ta - t0_job) / period, (tb - t0_job) / period
            if is_bit:
                yy = y + (0.65 if va else 0.1)
                ax.plot([xa, xb], [yy, yy], color='#1f4e79', lw=1.4)
                if xb != xa:
                    ax.plot([xb, xb], [y + 0.1, y + 0.65], color='#1f4e79', lw=0.6, alpha=0.35)
            else:
                ax.fill_between([xa, xb], y + 0.1, y + 0.65, color='#dbe8f5', lw=0)
                ax.plot([xa, xa], [y + 0.1, y + 0.65], color='#1f4e79', lw=0.8)
                ax.plot([xa, xb], [y + 0.1, y + 0.1], color='#1f4e79', lw=0.8)
                ax.plot([xa, xb], [y + 0.65, y + 0.65], color='#1f4e79', lw=0.8)
                txt = '?' if va is None else fmt(va)
                span = xb - xa
                if span * cpc >= len(txt) + 0.5:
                    ax.text((xa + xb) / 2, y + 0.375, txt, ha='center', va='center',
                            fontsize=7, family='monospace', color='#0b2540')
        ax.text(-0.01, y + 0.375, label, ha='right', va='center', fontsize=8,
                family='monospace', transform=ax.get_yaxis_transform())
    ax.set_xlim((t_lo - t0_job) / period, (t_hi - t0_job) / period)
    ax.set_ylim(-0.1, n)
    ax.set_yticks([])
    for s in ('left', 'right', 'top'):
        ax.spines[s].set_visible(False)
    ax.set_xlabel('clock cycle (from activate)', fontsize=8)
    ax.tick_params(axis='x', labelsize=7)
    ax.grid(axis='x', color='#cccccc', lw=0.4, alpha=0.6)
    ax.set_title(view['title'], fontsize=10, loc='left')
    fig.tight_layout()
    path = os.path.join(outdir, view['file'])
    fig.savefig(path, facecolor='white')
    plt.close(fig)
    print('wrote', path)


def main():
    if len(sys.argv) != 3:
        raise SystemExit(__doc__)
    vcd, outdir = sys.argv[1], sys.argv[2]
    os.makedirs(outdir, exist_ok=True)

    dec = str
    hx = lambda v: f'{v:x}'                       # noqa: E731
    s32 = lambda v: str(v - (1 << 32) if v >> 31 else v)  # noqa: E731
    w24 = lambda v: f'{v >> 16:02x}{(v >> 8) & 255:02x}{v & 255:02x}'  # noqa: E731  c2 c1 c0
    layer = lambda v: LAYER.get(v, str(v))        # noqa: E731
    cstate = lambda v: CSTATE.get(v, str(v))      # noqa: E731
    sel = lambda v: SEL.get(v, str(v))            # noqa: E731

    names = {
        'clk': T + 'clk',
        'act': T + 'csr_if.activate', 'done': T + 'csr_if.done', 'err': T + 'csr_if.error',
        'busy': D + 'dbg_busy_o', 'layer': D + 'layer', 'start': D + 'start',
        'edone': D + 'engine_done',
        'cstate': C + 'state_q', 'srcv': C + 'src_valid_q', 'imga': T + 'xmem_if.img_addr',
        'w1v': C + 'u_win1.window_valid_o', 'w2v': C + 'u_win2.window_valid_o',
        'inx': C + 'in_x', 'iny': C + 'in_y', 'bub': C + 'bubble_q',
        'lane': C + 'lane', 'first': C + 'arr_first', 'last': C + 'arr_last',
        'arrv': C + 'arr_valid', 'resv': C + 'arr_res_valid', 'p1v': C + 'pool1_valid',
        'awe': D + 'act_a_we', 'aaddr': D + 'act_a_addr', 'awd': D + 'act_a_wdata',
        'bwe': D + 'act_b_we', 'baddr': D + 'act_b_addr', 'bwd': D + 'act_b_wdata',
        'copy': C + 'copy_idx',
        'fcwr': D + 'u_fc.wr_pending', 'rwe': D + 'res_we', 'raddr': D + 'res_addr',
        'rwd': D + 'res_wdata',
        'dsel': T + 'acc_dbg.sel', 'daddr': T + 'acc_dbg.addr', 'drd': T + 'acc_dbg.rdata',
        'lane_q': D + 'dbg_lane_q',
    }
    sig = read_vcd(vcd, set(names.values()))
    g = {k: sig[v] for k, v in names.items()}

    clk_rises = [t for t, v in g['clk'] if v == 1]
    period = clk_rises[1] - clk_rises[0]
    t_act = first_time(g['act'], lambda v: v == 1)
    t_done_fall = [t for t, v in g['done'] if v == 0 and t > t_act][-1]
    t_p1 = first_time(g['p1v'], lambda v: v == 1, t_act)
    t_conv2 = first_time(g['layer'], lambda v: v == code(LAYER, 'CONV2'), t_act)
    t_w2 = first_time(g['w2v'], lambda v: v == 1, t_conv2)
    t_copy = first_time(g['cstate'], lambda v: v == code(CSTATE, 'COPY'), t_conv2)
    t_fc = first_time(g['layer'], lambda v: v == code(LAYER, 'FC'), t_act)
    t_end = first_time(g['done'], lambda v: v == 1, t_act)
    t_dbg = first_time(g['dsel'], lambda v: v == code(SEL, 'ACT_A'), t_end)
    P = period

    views = [
        dict(file='wave_csr_handshake.png',
             title='CSR handshake and layer sequence (v2_random): activate held until done; done held until activate drops',
             window=(t_act - 10 * P, t_done_fall + 10 * P), width=12,
             signals=[('activate', names['act']), ('done', names['done']),
                      ('error', names['err']), ('busy', names['busy']),
                      ('layer', names['layer'], layer),
                      ('conv state', names['cstate'], cstate),
                      ('start', names['start']), ('engine_done', names['edone'])]),
        dict(file='wave_conv1_stream.png',
             title='Conv1: one IMG byte per cycle -> window -> 75-multiplier array -> fused pool -> p1 word to ACT_B',
             window=(t_p1 - 40 * P, t_p1 + 8 * P), width=15,
             signals=[('IMG addr', names['imga'], dec), ('pixel valid', names['srcv']),
                      ('window valid', names['w1v']), ('array in', names['arrv']),
                      ('a1 valid', names['resv']), ('pool1 valid', names['p1v']),
                      ('ACT_B we', names['bwe']), ('ACT_B word', names['baddr'], dec),
                      ('ACT_B data', names['bwd'], w24)]),
        dict(file='wave_conv2_slices.png',
             title='Conv2: each 24-bit window is sent as lanes 0,1,2 (first/last), two idle reads after each window pixel',
             window=(t_w2 - 6 * P, t_w2 + 30 * P), width=12,
             signals=[('in x', names['inx'], dec), ('in y', names['iny'], dec),
                      ('bubble', names['bub'], dec), ('pixel valid', names['srcv']),
                      ('window valid', names['w2v']), ('lane', names['lane'], dec),
                      ('first', names['first']), ('last', names['last']),
                      ('array in', names['arrv']), ('a2 valid', names['resv']),
                      ('ACT_A we', names['awe']), ('ACT_A word', names['aaddr'], dec),
                      ('ACT_A data', names['awd'], w24)]),
        dict(file='wave_p2_copy_fc.png',
             title='End of Conv2: 16 p2 words copied into ACT_B, then FC starts',
             window=(t_copy - 4 * P, t_fc + 12 * P), width=12,
             signals=[('conv state', names['cstate'], cstate),
                      ('copy idx', names['copy'], dec), ('ACT_B we', names['bwe']),
                      ('ACT_B word', names['baddr'], dec), ('ACT_B data', names['bwd'], w24),
                      ('layer', names['layer'], layer),
                      ('engine_done', names['edone'])]),
        dict(file='wave_fc_argmax.png',
             title='FC: each logit is written to RES as its 48th MAC completes; RES[10] = argmax, then MAGIC',
             window=(t_end - 14 * P, t_end + 3 * P), width=12,
             signals=[('layer', names['layer'], layer),
                      ('logit ready', names['fcwr']), ('RES we', names['rwe']),
                      ('RES addr', names['raddr'], dec), ('RES data', names['rwd'], s32),
                      ('done', names['done'])]),
        dict(file='wave_debug_read.png',
             title='Debug port: byte address -> 24-bit word + lane, one cycle of latency (ACT_A byte 4 = word 1, lane 1)',
             window=(t_dbg - 2 * P, t_dbg + 5 * P), width=10,
             signals=[('dbg sel', names['dsel'], sel),
                      ('dbg addr', names['daddr'], dec), ('lane (reg)', names['lane_q'], dec),
                      ('dbg rdata', names['drd'], hx)]),
    ]
    for v in views:
        draw(v, sig, period, t_act, outdir)


if __name__ == '__main__':
    main()
