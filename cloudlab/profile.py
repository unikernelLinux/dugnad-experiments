"""One server, a set of drivers, and a jump node on a private LAN."""

import geni.portal as portal
import geni.rspec.pg as pg

IMAGE = "urn:publicid:IDN+emulab.net+image+emulab-ops//UBUNTU24-64-STD"

pc = portal.Context()
pc.defineParameter("serverType", "Server node type", portal.ParameterType.STRING, "xl170")
pc.defineParameter("serverPort", "CloudLab name (ethN) of the server experiment port",
                   portal.ParameterType.STRING, "")
pc.defineParameter("drivers", "Drivers as type:count,type:count. The first type is also "
                   "the type of driver1 (the mutilate master) and of the jump node",
                   portal.ParameterType.STRING, "xl170:11")
pc.defineParameter("jumpType", "Jump node type. Empty: the first driver type",
                   portal.ParameterType.STRING, "")
pc.defineParameter("cluster", "Cluster of all nodes (utah.cloudlab.us, emulab.net)",
                   portal.ParameterType.STRING, "utah.cloudlab.us")
pc.defineParameter("serverSpeed", "Speed (Mb/s) to request for the LAN port of the server. Empty: any",
                   portal.ParameterType.STRING, "")
pc.defineParameter("masterSpeed", "Speed (Mb/s) to request for the LAN port of each master. Empty: any",
                   portal.ParameterType.STRING, "")
pc.defineParameter("masters", "Number of mutilate masters: driver1 to driverN",
                   portal.ParameterType.STRING, "1")
params = pc.bindParameters()

# setup.sh passed on xl170 and m510. It is not tested on d430 and d710.
DRIVER_TYPES = ("xl170", "m510", "d430", "d710")
driver_types = []
try:
    for part in params.drivers.split(","):
        hwtype, count = part.split(":")
        if hwtype not in DRIVER_TYPES or int(count) < 1:
            raise ValueError(part)
        driver_types += [hwtype] * int(count)
except ValueError:
    pc.reportError(portal.ParameterError(
        "drivers must be type:count,... with types from %s" % ", ".join(DRIVER_TYPES), ["drivers"]))
    driver_types = ["xl170"]
if params.jumpType and params.jumpType not in DRIVER_TYPES:
    pc.reportError(portal.ParameterError(
        "jumpType must be empty or one of %s" % ", ".join(DRIVER_TYPES), ["jumpType"]))

# The d6515 also has a 25Gb Broadcom experiment port, which CloudLab may choose
# if the port is not set.
if params.serverType == "d6515" and not params.serverPort:
    pc.reportError(portal.ParameterError(
        "Set serverPort to a ConnectX-5 port of the d6515", ["serverPort"]))
pc.verifyParameters()

request = pc.makeRequestRSpec()

lan = request.LAN("lan")
# No bandwidth guarantee on switch trunks: the mapper refused 19 m510 nodes with one.
lan.best_effort = True
nodes = [("server", params.serverType, "192.168.1.1", params.serverPort, params.serverSpeed),
         ("jump", params.jumpType or driver_types[0], "192.168.1.2", "", "")]
for i, hwtype in enumerate(driver_types, 1):
    nodes.append(("driver%d" % i, hwtype, "192.168.1.%d" % (10 + i), "",
                  params.masterSpeed if i <= int(params.masters) else ""))

for name, hwtype, addr, port, speed in nodes:
    node = request.RawPC(name)
    node.component_manager_id = "urn:publicid:IDN+%s+authority+cm" % params.cluster
    node.hardware_type = hwtype
    node.disk_image = IMAGE
    iface = node.addInterface("if1")
    if port:
        iface.component_id = port
    # Some types have ports of more than one speed on the experiment network.
    if speed:
        iface.bandwidth = int(speed) * 1000
    iface.addAddress(pg.IPv4Address(addr, "255.255.255.0"))
    lan.addInterface(iface)

pc.printRequestRSpec(request)
