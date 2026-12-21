MAX_QPS=3000000
SERVER_LINK_SPEED=10000
MASTER_LINK_SPEED=10000
MASTERS=2
ARM_KARGS[dugnad-yield]="dugnad.domain=llc"
ARM_KARGS[dugnad]="dugnad.domain=llc"
case $EXP_NAME in
memcached-perf|memcached-flame)
	# One instance: "dugnad" is the kernel of the build (with the yield code).
	SYSTEMS="dugnad baseline" ;;
memcached-cotenant|memcached-cotenant-vary)
	SYSTEMS="dugnad-yield dugnad baseline-static baseline-shared baseline-cgroup" ;;&
memcached-cotenant-perf|memcached-cotenant-flame|memcached-cotenant-vary-perf)
	SYSTEMS="dugnad-yield dugnad baseline-shared" ;;&
memcached-cotenant*)
	# The kernel without the yield code (linux e4b655cc41ae).
	ARM_KERNEL[dugnad]=/home/ebm/dugnad-experiments/build/cloudlab/4948853ec904/vmlinuz ;;
esac
