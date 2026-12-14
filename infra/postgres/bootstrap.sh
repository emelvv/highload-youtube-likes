#!/usr/bin/env bash
# Runs on a dedicated Linux database VM. Never formats a disk with an existing signature.
set -euo pipefail

if [[ $# != 1 ]]; then
  echo 'Usage: bootstrap.sh /etc/youtube-likes/node.json' >&2
  exit 2
fi
if [[ ${LIKES_VALIDATE_ONLY:-0} != 1 ]]; then
  umask 077
fi

exec python3 - "$1" <<'PY'
import ipaddress
import json
import os
import pathlib
import re
import shlex
import subprocess
import sys

CONFIG = pathlib.Path("/etc/youtube-likes")
DATA = pathlib.Path("/srv/youtube-likes")
PG_BIN = "/usr/lib/postgresql/18/bin"
BACKUP = "/usr/local/sbin/likes-postgres-backup"


def run(*arguments):
    return subprocess.check_output(arguments, text=True).strip()


def put(path, content, mode=0o600, postgres=False):
    target = pathlib.Path(path)
    target.write_text(content)
    target.chmod(mode)
    if postgres:
        run("chown", "postgres:postgres", str(target))


def format_storage(expected, is_prod):
    block_devices = json.loads(run("lsblk", "--json", "--list", "--output",
                                  "PATH,TYPE,MODEL,MOUNTPOINTS"))["blockdevices"]
    root = run("findmnt", "-n", "-o", "SOURCE", "/")
    root_parent = run("lsblk", "-n", "-o", "PKNAME", root).splitlines()
    excluded = {root, *("/dev/" + name for name in root_parent)}
    model = "Amazon EC2 NVMe Instance Storage" if is_prod else "Amazon Elastic Block Store"
    devices = sorted(entry["path"] for entry in block_devices
                     if entry["type"] == "disk" and entry["path"] not in excluded
                     and (entry["model"] or "").strip() == model)
    if len(devices) != expected:
        raise SystemExit(f"Expected {expected} dedicated data devices, found {len(devices)}")
    if subprocess.run(["mountpoint", "-q", str(DATA)]).returncode == 0:
        mounted_device = run("findmnt", "-n", "-o", "SOURCE", str(DATA))
        if is_prod:
            if pathlib.Path(mounted_device).resolve() != pathlib.Path("/dev/md/likes").resolve():
                raise SystemExit("Unexpected PostgreSQL mount source")
        elif pathlib.Path(mounted_device).resolve() != pathlib.Path(devices[0]).resolve():
            raise SystemExit("Unexpected PostgreSQL mount source")
        return

    def fs_type(device):
        return subprocess.run(["blkid", "-p", "-s", "TYPE", "-o", "value", device],
                              capture_output=True, text=True, check=False).stdout.strip()

    def ensure_blank(device):
        signatures = run("wipefs", "--noheadings", "--output", "TYPE", device)
        if signatures:
            raise SystemExit(f"Refusing to overwrite signatures on {device}")

    if is_prod:
        block = "/dev/md/likes"
        if not pathlib.Path(block).exists():
            if all(fs_type(device) == "linux_raid_member" for device in devices):
                run("mdadm", "--assemble", block, *devices)
            else:
                for device in devices:
                    ensure_blank(device)
                run("mdadm", "--create", block, "--name=likes", "--level=10",
                    f"--raid-devices={expected}", "--run", *devices)
        expected_members = {os.path.basename(device) for device in devices}
        raid_members = {path.name for path in
                        pathlib.Path("/sys/class/block", pathlib.Path(block).resolve().name, "slaves").iterdir()}
        if raid_members != expected_members:
            raise SystemExit("Refusing to use a degraded or unexpected data array")
    else:
        block = devices[0]

    filesystem = fs_type(block)
    if not filesystem:
        ensure_blank(block)
        run("mkfs.xfs", block)
    elif filesystem != "xfs":
        raise SystemExit(f"Unexpected filesystem on {block}: {filesystem}")

    DATA.mkdir(mode=0o750, exist_ok=True)
    uuid = run("blkid", "-s", "UUID", "-o", "value", block)
    fstab = pathlib.Path("/etc/fstab")
    definitions = [line.split() for line in fstab.read_text().splitlines()
                   if line.strip() and not line.lstrip().startswith("#")]
    prior = [row for row in definitions if len(row) > 1 and row[1] == str(DATA)]
    if not prior:
        with fstab.open("a") as entry:
            entry.write(f"\nUUID={uuid} {DATA} xfs defaults,nofail 0 2\n")
    elif prior[0][0] != f"UUID={uuid}":
        raise SystemExit("Data volume UUID differs from fstab")
    run("mount", str(DATA))


node = json.loads(pathlib.Path(sys.argv[1]).read_text())
environment = node["environment"]
region = node["region"]
name = node["node_name"]
ip = str(ipaddress.IPv4Address(node["private_ip"]))
peers = node["postgres_peers"]
is_prod = environment == "prod"
storage_mode = "instance-store-raid10" if is_prod else "gp3"
if (environment not in {"dev", "prod"} or node["expected_data_devices"] != (8 if is_prod else 1)
        or node["storage_mode"] != storage_mode):
    raise SystemExit("Unexpected environment or data device count")
expected_role = "primary" if region == "eu-central-1" else "standby-region"
if region not in {"eu-central-1", "eu-west-1"} or node["cluster_role"] != expected_role:
    raise SystemExit("Unexpected role or region")
if len(peers) != (6 if is_prod else 1):
    raise SystemExit("Unexpected number of PostgreSQL peers")
peer_names = {peer["name"]: peer for peer in peers}
if len(peer_names) != len(peers) or peer_names[name]["ip"] != ip or peer_names[name]["region"] != region:
    raise SystemExit("Inconsistent PostgreSQL member list")
for peer in peers:
    if not re.fullmatch(r"[a-z][a-z0-9_]{2,62}", peer["name"]):
        raise SystemExit("Unsafe PostgreSQL member name")
    ipaddress.IPv4Address(peer["ip"])
regions = {peer["region"] for peer in peers}
assert regions == ({"eu-central-1", "eu-west-1"} if is_prod else {"eu-central-1"})
assert all(sum(peer["region"] == item for peer in peers) == (3 if is_prod else 1)
           for item in regions)
repositories = sorted(node["backup_repositories"], key=lambda repo: repo["region"])
if len(repositories) != len(regions) or {repo["region"] for repo in repositories} != regions:
    raise SystemExit("Expected one backup repository per region")
for repo in repositories:
    if not re.fullmatch(r"[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]", repo["bucket"]):
        raise SystemExit("Invalid S3 bucket")
# For a regional disaster, operators explicitly fence the former region and rebuild DCS before promotion.
local = sorted((peer for peer in peers if peer["region"] == "eu-central-1"), key=lambda peer: peer["name"])
remote = sorted((peer for peer in peers if peer["region"] == "eu-west-1"), key=lambda peer: peer["name"])
voters = local + remote[:2]
voter_list = ",".join(f'{peer["name"]}=https://{peer["ip"]}:2380' for peer in voters)
voter_hosts = [peer["ip"] + ":2379" for peer in voters]
pg_cidrs = sorted({str(ipaddress.IPv4Network(peer["ip"] + "/16", strict=False)) for peer in peers})
# Setting ANY with all six names leaves at most five matching WAL senders on the primary.
sync_names = "ANY 4 (" + ", ".join(sorted(peer_names)) + ")" if is_prod else ""
parameters = {
    "archive_mode": "on",
    "archive_command": "pgbackrest --stanza=likes archive-push %p",
    "archive_timeout": "60s",
    "max_connections": 700 if is_prod else 150,
    "superuser_reserved_connections": 10 if is_prod else 5,
    "shared_buffers": "128GB" if is_prod else "1GB",
    "wal_level": "replica",
    "max_wal_size": "512GB" if is_prod else "2GB",
    "max_slot_wal_keep_size": "512GB" if is_prod else "4GB",
    "wal_keep_size": "16GB" if is_prod else "512MB",
    "max_wal_senders": 16,
    "max_replication_slots": 16,
    "synchronous_commit": "on",
    "synchronous_standby_names": sync_names,
    "password_encryption": "scram-sha-256",
    "ssl": "on",
    "ssl_cert_file": str(CONFIG / "node.crt"),
    "ssl_key_file": str(CONFIG / "node.key"),
    "ssl_min_protocol_version": "TLSv1.2",
}
if os.getenv("LIKES_VALIDATE_ONLY") == "1":
    print(json.dumps({"sync_names": sync_names, "voters": voter_hosts,
                      "is_voter": any(peer["name"] == name for peer in voters),
                      "roles": {peer["name"]: peer["region"] for peer in peers},
                      "repositories": len(repositories), "parameters": parameters},
                     ensure_ascii=False))
    raise SystemExit(0)

secrets = json.loads(run("aws", "secretsmanager", "get-secret-value", "--region", region,
                         "--secret-id", node["secret_arn"], "--query", "SecretString", "--output", "text"))
certificate = secrets["node_tls"][name]
format_storage(node["expected_data_devices"], is_prod)
for directory in (DATA / "data", DATA / "etcd", DATA / "pgbackrest"):
    run("install", "-d", "-m", "0700", "-o", "postgres", "-g", "postgres", str(directory))
run("install", "-d", "-m", "0750", "-o", "root", "-g", "postgres", str(CONFIG))
run("install", "-d", "-m", "0750", "-o", "postgres", "-g", "postgres", "/var/log/pgbackrest")
put(CONFIG / "ca.crt", secrets["ca_crt"], 0o640, postgres=True)
put(CONFIG / "node.crt", certificate["crt"], 0o640, postgres=True)
put(CONFIG / "node.key", certificate["key"], postgres=True)
put("/etc/modules-load.d/likes-watchdog.conf", "softdog\n", 0o644)
put("/etc/udev/rules.d/60-likes-watchdog.rules",
    'KERNEL=="watchdog", OWNER="postgres", MODE="0600"\n', 0o644)
run("modprobe", "softdog")
run("chown", "postgres:postgres", "/dev/watchdog")
run("chmod", "0600", "/dev/watchdog")
patroni = {
    "scope": f"youtube-likes-{environment}",
    "namespace": "/likes",
    "name": name,
    "watchdog": {"mode": "required", "device": "/dev/watchdog", "safety_margin": -1},
    "restapi": {
        "listen": ip + ":8008", "connect_address": ip + ":8008",
        "certfile": str(CONFIG / "node.crt"), "keyfile": str(CONFIG / "node.key"),
        "cafile": str(CONFIG / "ca.crt"), "verify_client": "required",
    },
    "ctl": {"certfile": str(CONFIG / "node.crt"), "keyfile": str(CONFIG / "node.key"),
            "cacert": str(CONFIG / "ca.crt")},
    "etcd3": {"hosts": voter_hosts, "protocol": "https", "cacert": str(CONFIG / "ca.crt"),
              "cert": str(CONFIG / "node.crt"), "key": str(CONFIG / "node.key")},
    "tags": {"nofailover": node["cluster_role"] == "standby-region"},
    "bootstrap": {
        "dcs": {"ttl": 20, "loop_wait": 4, "retry_timeout": 4, "check_timeline": True,
                "maximum_lag_on_failover": 268435456, "synchronous_mode": "off",
                "postgresql": {"use_pg_rewind": True, "use_slots": True, "parameters": parameters}},
        "initdb": ["data-checksums", {"encoding": "UTF8"}],
    },
    "postgresql": {
        "listen": ip + ":5432", "connect_address": ip + ":5432",
        "bin_dir": PG_BIN, "data_dir": str(DATA / "data"),
        "authentication": {
            role: {"username": username, "password": secrets[secret], "sslmode": "verify-full",
                   "sslrootcert": str(CONFIG / "ca.crt")}
            for role, username, secret in (
                ("superuser", "postgres", "superuser_password"),
                ("replication", "replicator", "replication_password"),
                ("rewind", "rewind_user", "rewind_password"),
            )
        },
        "parameters": {"unix_socket_directories": "/run/postgresql"},
        "pg_hba": ["local all postgres peer"] + [
            f"hostssl replication replicator {cidr} scram-sha-256" for cidr in pg_cidrs
        ] + [f"hostssl all all {cidr} scram-sha-256" for cidr in pg_cidrs],
    },
}
# Patroni accepts JSON as a YAML 1.2 document.
put(CONFIG / "patroni.yml", json.dumps(patroni, indent=2) + "\n", postgres=True)

if any(peer["name"] == name for peer in voters):
    etcd_env = {
        "ETCD_NAME": name, "ETCD_DATA_DIR": str(DATA / "etcd"),
        "ETCD_LISTEN_PEER_URLS": f"https://{ip}:2380",
        "ETCD_INITIAL_ADVERTISE_PEER_URLS": f"https://{ip}:2380",
        "ETCD_LISTEN_CLIENT_URLS": f"https://{ip}:2379",
        "ETCD_ADVERTISE_CLIENT_URLS": f"https://{ip}:2379",
        "ETCD_INITIAL_CLUSTER": voter_list, "ETCD_INITIAL_CLUSTER_STATE": "new",
        "ETCD_INITIAL_CLUSTER_TOKEN": f"likes-{environment}-database",
        "ETCD_HEARTBEAT_INTERVAL": "250", "ETCD_ELECTION_TIMEOUT": "2000",
        "ETCD_CERT_FILE": str(CONFIG / "node.crt"), "ETCD_KEY_FILE": str(CONFIG / "node.key"),
        "ETCD_TRUSTED_CA_FILE": str(CONFIG / "ca.crt"), "ETCD_CLIENT_CERT_AUTH": "true",
        "ETCD_PEER_CERT_FILE": str(CONFIG / "node.crt"), "ETCD_PEER_KEY_FILE": str(CONFIG / "node.key"),
        "ETCD_PEER_TRUSTED_CA_FILE": str(CONFIG / "ca.crt"), "ETCD_PEER_CLIENT_CERT_AUTH": "true",
    }
    put(CONFIG / "etcd.env", "\n".join(f"{key}={value}" for key, value in etcd_env.items()) + "\n")
    put("/etc/systemd/system/likes-etcd.service", """[Unit]
After=network-online.target
Wants=network-online.target
RequiresMountsFor=/srv/youtube-likes
[Service]
User=postgres
EnvironmentFile=/etc/youtube-likes/etcd.env
ExecStart=/usr/local/bin/etcd
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
""", 0o644)

repo_config = [
    "[global]", "archive-async=y", f"spool-path={DATA / 'pgbackrest'}",
    "process-max=16" if is_prod else "process-max=2",
]
for index, repo in enumerate(repositories, 1):
    repo_config += [
        f"repo{index}-type=s3", f"repo{index}-s3-bucket={repo['bucket']}",
        f"repo{index}-s3-region={repo['region']}",
        f"repo{index}-s3-endpoint=s3.{repo['region']}.amazonaws.com",
        f"repo{index}-s3-key-type=auto", f"repo{index}-s3-uri-style=host",
        f"repo{index}-path=/pgbackrest/{environment}", f"repo{index}-retention-full-type=time",
        f"repo{index}-retention-full=30",
    ]
repo_config += ["[likes]", f"pg1-path={DATA / 'data'}", "pg1-socket-path=/run/postgresql"]
put("/etc/pgbackrest.conf", "\n".join(repo_config) + "\n", postgres=True)

put("/etc/systemd/system/likes-patroni.service", """[Unit]
After=network-online.target likes-etcd.service
Wants=network-online.target
RequiresMountsFor=/srv/youtube-likes
[Service]
User=postgres
RuntimeDirectory=postgresql
RuntimeDirectoryMode=0755
ExecStart=/usr/local/bin/patroni /etc/youtube-likes/patroni.yml
Restart=on-failure
RestartSec=3
[Install]
WantedBy=multi-user.target
""", 0o644)
backup_commands = []
for index, _ in enumerate(repositories, 1):
    backup_commands += [f"pgbackrest --stanza=likes --repo={index} info",
                        f"pgbackrest --stanza=likes --repo={index} --type=full backup"]
put(BACKUP, f"""#!/bin/bash
set -euo pipefail
export PATH={shlex.quote(PG_BIN)}:$PATH
if [[ $(psql -h /run/postgresql -d postgres -Atq -c 'SELECT pg_is_in_recovery()') != f ]]; then
  exit 0
fi
pgbackrest --stanza=likes stanza-create
""" + "\n".join(backup_commands) + "\n", 0o755)
put("/etc/systemd/system/likes-backup.service", f"""[Unit]
After=likes-patroni.service
RequiresMountsFor=/srv/youtube-likes
[Service]
Type=oneshot
User=postgres
ExecStart={BACKUP}
""", 0o644)
put("/etc/systemd/system/likes-backup.timer", """[Timer]
OnCalendar=*-*-* 02:00:00 UTC
Persistent=true
[Install]
WantedBy=timers.target
""", 0o644)
run("systemctl", "daemon-reload")
if any(peer["name"] == name for peer in voters):
    run("systemctl", "enable", "--now", "likes-etcd.service")
run("systemctl", "enable", "--now", "likes-patroni.service", "likes-backup.timer")
PY
