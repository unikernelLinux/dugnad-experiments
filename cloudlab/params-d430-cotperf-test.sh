# Short test of the three cotenant perf experiments: one arm, one level, two phases.
MAX_QPS=3000000
SERVER_LINK_SPEED=10000
MASTER_LINK_SPEED=10000
MASTERS=2
SYSTEMS="dugnad-yield"
ARM_KARGS[dugnad-yield]="dugnad.domain=llc"
COTENANT_PERF_QPS="2250000"
VARY_PHASES=2
