# Read the JSON of "portal-cli resgroup get" on stdin. Exit 0 if each node type
# of the reservation is approved, else print the ones that are not and exit 1.
import json, sys

def node_types(v):
    if isinstance(v, dict):
        if "nodetype" in v:
            yield v
        for x in v.values():
            yield from node_types(x)
    elif isinstance(v, list):
        for x in v:
            yield from node_types(x)

types = list(node_types(json.load(sys.stdin)))
pending = [t for t in types if not t.get("approved_at") or t.get("canceled_at") or t.get("deleted_at")]
for t in pending:
    print("not approved: %s x %s %s" % (t.get("count"), t.get("nodetype"), t.get("error") or ""), file=sys.stderr)
sys.exit(1 if pending or not types else 0)
