"""Shared color+marker cycle for multi-series line plots.

matplotlib's default color cycle only has 10 colors and silently wraps
(repeats) past that -- this is what happened on memcached-stats's
mgr-counters plot (11 series, series 1 and 11 landed on the same color).
Pairing every series with its own marker shape means two series stay
distinguishable even if a plot ever has enough series to repeat a color,
and the plot stays readable printed or viewed in black and white, where
color carries no information at all.
"""

COLORS = [
    'tab:blue', 'tab:orange', 'tab:green', 'tab:red', 'tab:purple',
    'tab:brown', 'tab:pink', 'tab:gray', 'tab:olive', 'tab:cyan',
    'black', 'gold',
]
MARKERS = ['o', 's', '^', 'D', 'v', 'P', 'X', '*', '<', '>', 'h', '+']


def style(i):
    """(color, marker) for the i-th series in a plot -- cycles every 12."""
    return COLORS[i % len(COLORS)], MARKERS[i % len(MARKERS)]
