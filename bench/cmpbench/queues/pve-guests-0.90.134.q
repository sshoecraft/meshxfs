# Every pair row's guest workloads (Proxmox guests cloned from VM 100 at 2, 4
# and 8; XFS on one host at 2 and 4), after the first pass's guest runs were
# all voided by harness defects: one shared DHCP lease (VM 100's machine-id),
# a stamp write sized past its bound, then the LAN's DHCP pool drained by
# random clone identities (each guest slot now has a fixed MAC and SMBIOS
# uuid).  Each invocation forms the filesystem fresh.
#
#   CMPBENCH_RESULTS=bench/cmpbench/results-0.90.134 bench/cmpbench/queue.sh bench/cmpbench/queues/pve-guests-0.90.134.q

run pve_vms.sh offline
p-qnap xfs 1 guests-2 guests-4
p-qnap mxfs-tcp 2 guests-2 guests-4 guests-8
p-qnap gfs2 2 guests-2 guests-4 guests-8
p-qnap ocfs2 2 guests-2 guests-4 guests-8
run pve_vms.sh online
p-drbd mxfs-tcp 2 guests-2 guests-4 guests-8
p-drbd xfs 1 guests-2 guests-4
