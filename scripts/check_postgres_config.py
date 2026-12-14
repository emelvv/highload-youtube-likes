#!/usr/bin/env python3
"""Exercise the same bootstrap inputs as cloud-init without disks, credentials or services."""
import json
import os
from pathlib import Path
import subprocess
import tempfile

PROJECT = Path(__file__).resolve().parents[1]
BOOTSTRAP = PROJECT / "infra/postgres/bootstrap.sh"


def members(environment):
    if environment == "dev":
        return [{"region": "eu-central-1", "name": "pg_dev_a", "ip": "10.50.20.20"}]
    regions = (("eu-central-1", "fra", 60), ("eu-west-1", "dub", 70))
    return [
        {"region": region, "name": f"pg_{city}_{zone}", "ip": f"10.{cidr}.{20 + index}.20"}
        for region, city, cidr in regions for index, zone in enumerate("abc")
    ]


def check(environment, path):
    peers = members(environment)
    is_prod = environment == "prod"
    repositories = [
        {"region": region, "bucket": f"youtube-likes-dry-run-{environment}-{region}"}
        for region in sorted({peer["region"] for peer in peers})
    ]
    total_voters = 0
    for peer in peers:
        config = {
            "environment": environment, "region": peer["region"], "node_name": peer["name"],
            "cluster_role": "primary" if peer["region"] == "eu-central-1" else "standby-region",
            "private_ip": peer["ip"], "postgres_peers": peers, "backup_repositories": repositories,
            "secret_arn": "unused-in-local-validation", "expected_data_devices": 8 if is_prod else 1,
            "storage_mode": "instance-store-raid10" if is_prod else "gp3",
        }
        path.write_text(json.dumps(config))
        output = subprocess.check_output(["bash", str(BOOTSTRAP), str(path)], text=True,
                                         env=os.environ | {"LIKES_VALIDATE_ONLY": "1"})
        checked = json.loads(output)
        assert len(checked["voters"]) == (5 if is_prod else 1)
        assert checked["repositories"] == len(repositories)
        assert checked["parameters"]["ssl"] == checked["parameters"]["synchronous_commit"] == "on"
        assert set(checked["roles"]) == {item["name"] for item in peers}
        if is_prod:
            assert checked["sync_names"].startswith("ANY 4 (")
            assert all(item["name"] in checked["sync_names"] for item in peers)
        else:
            assert checked["sync_names"] == ""
        total_voters += checked["is_voter"]
    assert total_voters == (5 if is_prod else 1)
    print(f"{environment}: validated {len(peers)} PostgreSQL member configs, {total_voters} DCS voters")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as work:
        for environment in ("dev", "prod"):
            check(environment, Path(work) / "node.json")
