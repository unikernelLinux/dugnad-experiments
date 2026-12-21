MAX_QPS=3000000
SERVER_LINK_SPEED=10000
MASTER_LINK_SPEED=10000
MASTERS=2
SYSTEMS="dugnad-yield dugnad baseline-static baseline-shared baseline-cgroup"
ARM_KARGS[dugnad-yield]="dugnad.domain=llc"
ARM_KARGS[dugnad]="dugnad.domain=llc"
# The kernel without the yield code (linux e4b655cc41ae).
ARM_KERNEL[dugnad]=/home/ebm/dugnad-experiments/build/cloudlab/4948853ec904/vmlinuz
