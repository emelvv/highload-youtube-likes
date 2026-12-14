# Cloud configuration

This root module creates cloud resources only. The separate `../platform/` root
installs Istio, metrics-server, the gp3 StorageClass and Prometheus using a
different state. No cloud resources have been created for this submission.

| Setting | dev | prod, per region |
|---|---|---|
| Regions | `eu-central-1` | primary `eu-central-1`, warm DR `eu-west-1` |
| EKS name | `youtube-likes-dev-eu-central-1` | `youtube-likes-prod-<region>` |
| Kubernetes | EKS 1.34, AL2023 workers | EKS 1.34, AL2023 workers |
| Worker placement | 1 AZ × 1 `m7i.xlarge` | 3 AZ × 2 `m7i.4xlarge` |
| PostgreSQL 18 | 1 `m7i.xlarge`, dedicated 100 GiB gp3, 3000 IOPS / 250 MiB/s | 3 `i7ie.24xlarge`, one per AZ, 8 × 7.5 TB local NVMe in RAID10 per VM |
| Redis OSS 7.1 | 1 `cache.t4g.small` | 1 primary + 2 replicas, `cache.r7g.large`, separate AZs |
| Ingress | Terraform NLB | Terraform NLB in each region |

EKS requires subnets in at least two availability zones even for a cluster whose
workers use a single zone. Therefore dev has two control-plane subnet pairs but
only one compute/data zone and one NAT gateway. Prod has an independent NAT
gateway in each of its three zones. PostgreSQL has no public IP, no SSH ingress,
and uses SSM Session Manager for authorized administration.

The two prod VPCs use non-overlapping CIDRs and explicit bidirectional routes
over inter-region VPC peering. Local worker security groups can reach SQL/TLS
5432 and Redis/TLS 6379. The other region's worker subnets can reach SQL 5432;
only the six database private `/32` addresses can reach replication 5432,
Patroni mTLS 8008 and etcd TLS 2379/2380. The checked-in PostgreSQL bootstrap
enforces authenticated encrypted database/control traffic; peering itself does
not replace TLS.

## Prerequisites before an authorized deployment

The following are external inputs, not invented account-specific resources:

1. Use authorized AWS credentials and adequate regional quotas. Availability of
   the selected instance types and sustained I/O/network performance must be
   checked in both selected regions/AZs. Specifications are capacity limits,
   not measured performance or an achieved SLO.
2. Replace `198.51.100.0/24` in the tfvars files with the operator's trusted
   egress CIDR. The EKS endpoint also has private access; the public endpoint
   never permits `0.0.0.0/0` in this configuration.
3. Build an x86-64 Ubuntu 24.04 image in each region with cloud-init, AWS CLI,
   AWS SSM Agent, Python 3/PyYAML, PostgreSQL 18 tools/server, Patroni 4.1.5,
   etcd, pgBackRest, mdadm and XFS tools. Set the regional SSM parameter named
   in `postgres_ami_parameter` to its AMI ID. Do not start a pre-initialized
   database or etcd service in the image. Package and bootstrap details are in
   `../postgres/`.
4. Create the regional Secrets Manager secret named by `postgres_secret_name`
   with the fields required by `../postgres/bootstrap.sh`. Include certificates
   whose private-IP SANs and node names match `postgres_nodes`, signed by the
   chosen private CA. Terraform reads only secret metadata; each VM fetches
   the value under its narrowly scoped IAM role. This configuration assumes the
   AWS-managed Secrets Manager encryption key; a custom CMK additionally needs
   a scoped `kms:Decrypt` grant.
5. Supply the ElastiCache AUTH token from the external secret manager through
   the sensitive runtime variable `TF_VAR_redis_auth_token`. Use 16–128
   supported characters. Do not put its value in tfvars, shell history, reports
   or the repository. The chosen provider resource stores this sensitive input
   in Terraform state; protect the remote state accordingly. Application
   credentials and CA material are provisioned by the separately documented
   secret workflow, not embedded in application values.
6. Prepare an existing private, versioned and encrypted S3 bucket in
   `eu-central-1` for the backend. Replace the example bucket name consistently
   in both cloud and platform `envs/*.backend.hcl`. The backend is deliberately
   not created by the state that depends on it. Four keys isolate dev/prod and
   cloud/platform: `youtube-likes/{dev,prod}/{cloud,platform}.tfstate`.
   Backend IAM needs `s3:ListBucket`, read/write of its permitted state object,
   and read/write/delete of that object's `.tflock` object. `use_lockfile=true`
   enables S3 state locking; no DynamoDB table is used.

Use the same code and choose `envs/dev.tfvars` or `envs/prod.tfvars`; the prod
cloud state contains both regions. Do not initialize with a production backend
or execute `plan`/`apply` as part of the offline submission checks.

```bash
cd infra/terraform
tofu init -backend=false
tofu validate
tofu fmt -check -recursive
```

These commands validate provider schemas and references without AWS credentials
or creation of resources. They do not prove that the AMIs/secrets exist, that
quotas are granted, or that numerical capacity, availability and recovery
targets have been reached. `validate` does not read `.tfvars`; those values are
checked separately by the project verification script. EKS 1.34 uses extended
support in the declared December 2026 deployment window, and the support policy
is explicit so AWS does not silently select a different tested minor version.

## PostgreSQL installation contract

Terraform writes a compressed copy of the checked-in
`../postgres/bootstrap.sh` to `/usr/local/sbin/likes-postgres-bootstrap`, and a
non-secret JSON configuration to `/etc/youtube-likes/node.json`, then invokes
the script with the JSON path. Files are root-owned with modes `0700`/`0600`.
The JSON contains `environment`, `region`, `cluster_role`, `node_name`,
`private_ip`, all `postgres_peers`, `backup_repositories`, `secret_arn`,
`expected_data_devices` and `storage_mode`. Prod node names are `pg_fra_a` through
`pg_fra_c` and `pg_dub_a` through `pg_dub_c`; dev has only `pg_dev_a`.

The AMI and bootstrap must never format an existing signed filesystem or the
root disk. Prod data is on eight encrypted local NVMe devices, RAID10 giving
about 30 TB decimal usable before filesystem/RAID overhead. Instance-store data
is lost on stop/termination or host loss: SQL replication, durable WAL and dual
backup repositories provide the required protection; RAID is not a backup.
Dev uses a dedicated encrypted gp3 data disk retained on VM termination.

The selected prod host has a nominal 100 Gbit/s interface. The homework's
4 GB/s useful restore requirement is an acceptance target for an appropriately
parallel donor/receiver transfer, not a guarantee for one TCP connection or
unmeasured disks. Restore tests must cover flow limits, network paths,
encryption/CPU, filesystem throughput and PostgreSQL catch-up.

Each regional backup bucket denies public access, uses encryption at rest and
denies requests without TLS. Both regional PostgreSQL roles can access both
repositories, so either surviving region can restore. pgBackRest expires
complete backup chains after 30 days; S3 only expires noncurrent versions and
incomplete multipart uploads, preserving current backup-chain objects.
Redis is disposable: automatic snapshots are disabled, the application TTL is
at most 2 seconds, and a cold cache is repopulated from SQL. Regional caches
are intentionally independent; no cache is a durable source of truth.

## Ingress and state boundary

The NLB is created by `aws_lb`, not a Kubernetes controller. TCP 443 forwards
to the instance target group at NodePort 30443; TLS is terminated by Istio.
Readiness is HTTP NodePort 30021, path `/healthz/ready`. Cross-zone distribution
is enabled. Each managed node group's backing ASG is attached to the target
group so replacement workers register without editing instance IDs. The
platform gateway Service uses those same fixed NodePorts and no `LoadBalancer`
Service. There is no public plaintext listener.

Platform configuration uses the cluster names and regions shown above; the
non-secret `clusters` output also exposes endpoint/CA metadata. `ingress`
provides regional NLB DNS names for the documented traffic-switch procedure.
EBS CSI is installed as an EKS add-on under a dedicated IRSA role, while the
separate platform state creates its gp3 StorageClass and Prometheus PVCs.
The backup buckets and backend bucket serve different purposes and have
different lifecycle rules.

## Official references

- [AWS provider 6.26.0](https://registry.terraform.io/providers/hashicorp/aws/6.26.0/docs)
- [Managed EKS node groups](https://registry.terraform.io/providers/hashicorp/aws/6.26.0/docs/resources/eks_node_group)
- [ASG target-group attachment](https://registry.terraform.io/providers/hashicorp/aws/6.26.0/docs/resources/autoscaling_attachment)
- [EKS Kubernetes support lifecycle](https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html)
- [EC2 storage-optimized instance specifications](https://docs.aws.amazon.com/ec2/latest/instancetypes/so.html)
- [I7i/I7ie specifications](https://aws.amazon.com/ec2/instance-types/i7i/)
- [Redis replication-group schema](https://registry.terraform.io/providers/hashicorp/aws/6.26.0/docs/resources/elasticache_replication_group)
- [S3 state locking and required IAM](https://developer.hashicorp.com/terraform/language/backend/s3)
