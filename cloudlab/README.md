# Experiments on CloudLab

These scripts reserve nodes on CloudLab, start an experiment, run the
memcached experiments on it, and release the nodes if all runs passed.

One command does all of it:

```
cloudlab/schedule.sh <server type> <drivers> <parameter file or -> <experiment>...
```

Example: a d6515 server, 15 xl170 drivers, the latency sweep and the perf run.

```
cloudlab/schedule.sh d6515 xl170:15 cloudlab/params-d6515.sh memcached memcached-perf
```

## What you get

- One server, a set of drivers and one jump node on a private LAN
  (192.168.1.0/24). The server is 192.168.1.1.
- The jump node is the only way in. All other public ports are blocked.
- The server has Ubuntu on disk. For each arm it boots our kernel and an
  appliance image from RAM, one time, through GRUB. A reset goes back to
  Ubuntu.
- `driver1` is the mutilate master and measures the latency. The other
  drivers are agents and only make load. Each agent runs one thread for each
  logical CPU.

## Before the first use

1. **CloudLab account and project.** `schedule.sh` has the project name
   (`PROJECT`) and the profile name (`PROFILE`) at its top. Change them to
   yours.
2. **Profile.** Make a profile in your project from `profile.py`, with the
   name in `PROFILE`. After each change of `profile.py`, update the profile in
   the portal and save it. An experiment uses the profile as it was when the
   experiment was made.
3. **`portal-cli`.** Install the CloudLab portal client so that `portal-cli`
   is in `~/.local/bin` or in `PATH`.
4. **Token.** Make an API token in the portal. Put it in
   `~/.config/cloudlab/token`, readable only by you. Do not commit it.
5. **Tools on your host:** `python3`, `ssh`, `rsync`, `sshpass`, `systemd`
   with a user session, and QEMU for the boot check in `build.sh`.
6. **Sources.** `build.sh` reads `~/dugnad` (with `linux/` and
   `memcached/memcached`, branches `vanilla` and `dugnad`) and the mutilate
   binary in `exp-runners/memcached/mutilate`.

`requirements.txt` is only for a local run of `profile.py`. It is not
necessary for the experiments.

## How a run goes

1. `schedule.sh` estimates the run time (`ESTIMATE=1 cloudlab/run.sh ...`),
   rounds up to full hours and adds one hour.
2. It builds the images (`build.sh`). The same sources give the same
   directory in `build/cloudlab/`, so there is no second build. The run keeps
   this directory: a later build does not change a run that waits.
3. It shows a summary and asks before it reserves. Check the `nodes`,
   `bindings` and `images` lines.
4. It makes the reservation and the experiment, a new ssh key for this run
   (`~/.ssh/cloudlab-<name>`), and a systemd user timer for the start time.
   You can log out. The timer survives a reboot of your host.
5. At the start time the service waits for the nodes, then runs `setup.sh`
   and `run.sh` for each experiment.
6. If all experiments passed, it terminates the experiment, deletes the
   reservation and removes the key.
7. If one failed, it leaves the nodes for diagnosis until the reservation
   ends. Release them with `cloudlab/schedule.sh --release <name>`.

A run passed if `run.log` ends with `DONE, failures: 0`, no result file is
empty, and each mutilate output has a result.

## Where things are

| What | Where |
|---|---|
| State and log of each run | `cloudlab/scheduled/<name>.env`, `.log`, `.manifest.json`, `.ssh_config` |
| State of a run that is released | `cloudlab/scheduled/<name>.done` |
| Results | `experiments/cloudlab/<experiment>-<UTC time>/` |
| Images | `build/cloudlab/<key>/` |

Do not commit `cloudlab/scheduled/`, `cloudlab/manifest.json` or
`cloudlab/ssh_config`. They hold ids and node access data of your runs.

In each result directory:

- `setup.txt`: parameters, source commits and image checksums of the run.
- `run.log`, `failures.log`: progress and failed arms.
- `boot-server.log`: one entry for each boot of the appliance.
- `nic-<arm>.txt`: driver, PCI address and speed of the server LAN port.
- `nic-master.txt`: the same for the LAN port of `driver1`.

## Options of `schedule.sh`

All are environment variables.

| Variable | Effect |
|---|---|
| `START_AT` | Start time, in local time (for example `"16:15"`). Without it: now, then each full hour, up to the time that the CloudLab search offers. |
| `CLUSTER` | Cluster of all nodes. Default `utah.cloudlab.us`. For Emulab: `emulab.net`. |
| `JUMP_TYPE` | Node type of the jump node. Default: the first driver type. |
| `RES_ID` | Use a reservation that exists. Give the same `START_AT` as its start time. |

`<drivers>` is `type:count,type:count`. The first type is the type of
`driver1`. All nodes must be in one cluster.

## Parameter file

A shell file that `run.sh` reads after the workload defaults in
`exp-runners/<experiment>/<experiment>.sh`. Use `-` for none.

| Variable | Effect |
|---|---|
| `MAX_QPS` | Top load. The sweep goes to it in steps of 5%. It is the 100% level of the perf, flame and stats runs. |
| `SYSTEMS` | The arms, for example `"dugnad baseline"`. Set it here; the environment does not change it. |
| `ARM_KARGS[<system>]` | Kernel arguments for the arms of that system only. |
| `SERVER_PORT` | Name (`ethN`) of the server LAN port, as the Utah hardware page shows it. |
| `SERVER_LINK_SPEED` | Speed in Mb/s. The profile requests it for the server LAN port, and the arm stops if the port has a different speed. |
| `MASTER_LINK_SPEED` | The same for `driver1`. The run stops before the first arm. |

Experiments: `memcached` (latency sweep), `memcached-perf`, `memcached-flame`,
`memcached-stats` (Dugnad arms only, on a kernel with `CONFIG_DUGNAD_STATS`;
its latency is not comparable with the others).

## Node types

| Type | Cluster | Use | Status |
|---|---|---|---|
| xl170 | Utah | server, driver | works |
| d6515 | Utah | server | works. Set `SERVER_PORT=eth4`: the node also has a 25 Gb/s Broadcom port on the experiment network. |
| m510 | Utah | driver, jump | works |
| m510 | Utah | server | does not work: the appliance does not load `mlx4_en`, and the queue setup fails. |
| d430 | Emulab | server, master | works. It has 1 Gb/s and 10 Gb/s ports on the experiment network and two hardware variants, so a port name is not safe. Set the two `LINK_SPEED` variables to 10000. |
| d710 | Emulab | agent, jump | works. 1 Gb/s. Three nodes (24 threads) made about 870K requests/s in one test. |

To add a type, add it to `DRIVER_TYPES` in `profile.py` if it is a driver,
then do a short run and read `boot-server.log` and the `nic-*.txt` files.

## Things that can go wrong

- **A reservation is not always approved.** A large or long reservation can
  wait for approval by CloudLab staff. Until then it holds no nodes, and
  CloudLab can delete it. `schedule.sh` does not show this state: it prints
  "reserved" for both. Look at the reservation in the portal.
- **The reservation search never offers the present time.** That is why the
  script tries a reservation from now first.
- **A timeout is not a refusal.** CloudLab can make the reservation after
  the client gave up. The script looks for it. If it reports a timeout, run
  `portal-cli resgroup list` and use `RES_ID`.
- **Runs can overlap,** each with its own nodes. But a run that waits reads
  the scripts and the parameter file when it starts, not when you scheduled
  it. Do not change them in a way that breaks a waiting run. Do not switch
  branches while a run is active.
- **Compare only arms from one run.** The baseline p99 moved by 10 to 25%
  between two nodes of the same type. Arms that you compare must be on the
  same server in the same run.
- **Check that the drivers were not the limit.** Compare the achieved QPS
  with the target in the mutilate output before you read the latency.

## Other scripts

| Script | Use |
|---|---|
| `setup.sh` | Writes the ssh config from a manifest and locks down the nodes. `schedule.sh` calls it. |
| `run.sh` | Runs one experiment on nodes that are set up. Needs `SSH_CONFIG` and `IMAGES`. |
| `build.sh` | Builds kernels, appliance images and the mutilate bundle. Prints the directory. |
| `first-boot.sh` | Boots each image once on the server with no load. For a new node type. |
| `add-run-key.sh` | Makes a key for runs by hand after `setup.sh`. Not necessary with `schedule.sh`. |
| `lockdown.sh` | Runs on a node: drops new connections from the public network. |
| `bundle-mutilate.sh` | Packs mutilate with its libraries for stock Ubuntu. |
| `console-test.py` | Checks a serial console for data loss. |
| `../common/cloudlab-runner.sh` | Boot layer: copies the images, sets the GRUB one-time entry, waits for the appliance. |

## To use this for a different workload

`schedule.sh`, `setup.sh`, `profile.py` and `common/cloudlab-runner.sh` do
not depend on memcached. `run.sh` and `build.sh` do. Write your own `run.sh`
with the same interface: `run.sh <experiment> [parameter file]`, with
`ESTIMATE=1` to print the run time in seconds, `OUT_DIR` for the results,
and `DONE, failures: 0` as the last line of `run.log` on success.
