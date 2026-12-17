"""Print the number of nonterminal Kubernetes Jobs in a JSON list."""

import json
import sys


jobs = json.load(sys.stdin)["items"]
unfinished = 0
for job in jobs:
    conditions = job.get("status", {}).get("conditions", [])
    terminal = any(
        condition.get("type") in ("Complete", "Failed")
        and condition.get("status") == "True"
        for condition in conditions
    )
    if not terminal:
        unfinished += 1

print(unfinished)
