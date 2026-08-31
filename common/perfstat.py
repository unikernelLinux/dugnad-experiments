"""Shared `perf stat -x <tab>` output parsing, used by the perf-counter
exp-runners' plot.py (memcached-perf, memcached-cotenant-perf).
"""

import math
import re

# perf event names (cycles, task-clock, LLC-load-misses, ...) look like
# this; used to locate the event-name column by content rather than a
# fixed index, since the exact column count in `perf stat -x` output can
# vary (e.g. with/without a run-time-percentage column).
_EVENT_NAME_RE = re.compile(r'^[A-Za-z0-9_][A-Za-z0-9_.:/-]*$')


def parse_perfstat_tsv(path):
    """Parses a `perf stat -e ... -x <tab> -o path` output file into
    {event_name: value_or_nan}. Value is nan for a `<not counted>` or
    `<not supported>` row (event unavailable on this CPU) rather than a
    missing dict entry, so downstream code can plot every requested
    counter without a KeyError.
    """
    counters = {}
    with open(path) as f:
        for line in f:
            line = line.rstrip('\n')
            if not line or line.startswith('#'):
                continue
            fields = line.split('\t')
            raw_value = fields[0].strip()

            event = None
            for field in fields[1:]:
                field = field.strip()
                if field and not field.endswith('%') and _EVENT_NAME_RE.match(field):
                    event = field
                    break
            if event is None:
                continue

            if raw_value in ('<not counted>', '<not supported>'):
                counters[event] = math.nan
                continue
            try:
                counters[event] = float(raw_value.replace(',', ''))
            except ValueError:
                counters[event] = math.nan
    return counters


def compute_ipc(counters):
    """instructions / cycles, or nan if either is missing, zero, or NaN."""
    cycles = counters.get('cycles', math.nan)
    instructions = counters.get('instructions', math.nan)
    if not cycles or math.isnan(cycles) or math.isnan(instructions):
        return math.nan
    return instructions / cycles
