"""Shared `perf stat -x,` output parsing, used by the perf-counter
exp-runners' plot.py (memcached-perf, memcached-cotenant-perf).
"""

import math

import pandas as pd

# perf's CSV layout is value,unit,event,time_enabled_ns,pct_running -- but
# perf appends extra trailing metric-annotation fields on some rows (e.g.
# an auto-computed "insn per cycle" when both cycles and instructions are
# requested), so rows are ragged. A generous fixed column budget (never
# actually filled) lets pandas read the file without erroring on "too many
# fields" on those rows, without hand-parsing the line ourselves.
_MAX_COLUMNS = 20


def parse_perfstat_csv(path):
    """Parses a `perf stat -e ... -x, -o path` output file into
    {event_name: value_or_nan}. pandas' to_numeric coercion turns a
    `<not counted>`/`<not supported>` value (event unavailable on this
    CPU) into NaN automatically, so downstream code can plot every
    requested counter without a KeyError.
    """
    df = pd.read_csv(path, header=None, comment='#', engine='python',
                      names=range(_MAX_COLUMNS), dtype=str)
    value = pd.to_numeric(df[0], errors='coerce')
    event = df[2].str.strip()
    return dict(zip(event, value))


def compute_ipc(counters):
    """instructions / cycles, or nan if either is missing, zero, or NaN."""
    cycles = counters.get('cycles', math.nan)
    instructions = counters.get('instructions', math.nan)
    if not cycles or math.isnan(cycles) or math.isnan(instructions):
        return math.nan
    return instructions / cycles
