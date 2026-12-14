#!/usr/bin/env python3
"""Check peak sizing and per-node placement (CPU in millicores, memory in MiB)."""
from collections import Counter
from math import ceil

RESOURCES = {
    "gateway": (1100, 640),
    "counter": (1100, 640),
    "reaction": (1100, 640),
    "worker": (600, 640),
    "canary": (1100, 640),
    "ingress": (350, 384),
    "istiod": (300, 256),
    "prometheus": (900, 3840),
    "operator": (200, 512),
    "metrics": (100, 200),
    "daemonsets": (350, 768),
    "eks-services": (500, 1024),
}

FIXED = {
    "gateway": 9, "counter": 15, "reaction": 6, "worker": 3, "canary": 1,
    "ingress": 3, "istiod": 3, "prometheus": 2, "operator": 1, "metrics": 2,
    "eks-services": 1,
}

# These placements reserve both Prometheus pods, even while the lost AZ's zonal
# volume needs replacement. The surviving replica can already scrape traffic.
PLACEMENTS = {
    "steady": {
        "A1": {"gateway": 2, "counter": 3, "reaction": 1, "worker": 1,
               "ingress": 1, "prometheus": 1, "metrics": 1},
        "A2": {"gateway": 1, "counter": 2, "reaction": 1, "canary": 1,
               "istiod": 1, "operator": 1, "eks-services": 1},
        "B1": {"gateway": 2, "counter": 3, "reaction": 1, "worker": 1,
               "ingress": 1, "prometheus": 1, "metrics": 1},
        "B2": {"gateway": 1, "counter": 2, "reaction": 1, "istiod": 1},
        "C1": {"gateway": 2, "counter": 3, "reaction": 1, "worker": 1, "ingress": 1},
        "C2": {"gateway": 1, "counter": 2, "reaction": 1, "istiod": 1},
    },
    "one-zone-failed": {
        "X1": {"gateway": 2, "counter": 4, "reaction": 2, "worker": 1,
               "ingress": 1, "istiod": 1, "prometheus": 1, "metrics": 1, "operator": 1},
        "X2": {"gateway": 3, "counter": 4, "reaction": 1, "worker": 1,
               "canary": 1, "ingress": 1, "eks-services": 1},
        "Y1": {"gateway": 2, "counter": 4, "reaction": 2, "worker": 1,
               "ingress": 1, "istiod": 1, "prometheus": 1, "metrics": 1},
        "Y2": {"gateway": 2, "counter": 3, "reaction": 1, "istiod": 1},
    },
}

DEV = {
    "gateway": (300, 384), "counter": (300, 384), "reaction": (300, 384),
    "worker": (200, 384), "ingress": (250, 256), "istiod": (250, 256),
    "prometheus": (400, 832), "operator": (100, 192), "metrics": (100, 200),
    "daemonsets": RESOURCES["daemonsets"], "eks-services": RESOURCES["eks-services"],
}


def totals(counts, resources):
    return tuple(sum(count * resources[name][index] for name, count in counts.items())
                 for index in range(2))


def peak():
    # Per-operation wall-clock-independent CPU coefficients are design estimates.
    demand = {
        "gateway": 12000 * 0.17 + 4452 * 0.40,
        "counter": 12000 * 0.40,
        "reaction": 1450 * 1.00 + 3000 * 0.35 + 2 * 0.60,
        "worker": 26 * 8.00,
    }
    fit = {"gateway": 6, "counter": 8, "reaction": 4, "worker": 1}
    for service, cpu_millicores in demand.items():
        maximum = 350 if service == "worker" else 700
        peak_replicas = ceil(cpu_millicores / maximum)
        assert peak_replicas <= fit[service], (service, peak_replicas)
        print(f"{service}: {cpu_millicores:.1f}m, peak {peak_replicas}, surviving {fit[service]}")


def placement():
    for scenario, nodes in PLACEMENTS.items():
        counts = Counter()
        for name, workloads in nodes.items():
            workloads = Counter(workloads) + Counter({"daemonsets": 1})
            counts.update(workloads)
            cpu, memory = totals(workloads, RESOURCES)
            assert cpu <= 14000 and memory <= 57344, (scenario, name, cpu, memory)
            print(f"{scenario} / {name}: {cpu}m, {memory} MiB")
        assert counts == Counter(FIXED) + Counter({"daemonsets": len(nodes)})
        print(f"{scenario}: {totals(counts, RESOURCES)}")
    cpu, memory = totals(dict.fromkeys(DEV, 1), DEV)
    assert cpu <= 3400 and memory <= 13312
    print(f"dev: {cpu}m, {memory} MiB")


if __name__ == "__main__":
    peak()
    placement()
