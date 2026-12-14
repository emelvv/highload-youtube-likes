data "aws_ssm_parameter" "postgres_ami" {
  name            = var.postgres_ami_parameter
  with_decryption = false
}

data "aws_secretsmanager_secret" "postgres" {
  name = var.postgres_secret_name
}

resource "aws_s3_bucket" "backups" {
  bucket        = var.backup_bucket_name
  force_destroy = false
  tags          = merge(var.tags, { Name = "${local.name}-postgres-backups" })
}

resource "aws_s3_bucket_public_access_block" "backups" {
  bucket                  = aws_s3_bucket.backups.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_ownership_controls" "backups" {
  bucket = aws_s3_bucket.backups.id
  rule {
    object_ownership = "BucketOwnerEnforced"
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_versioning" "backups" {
  bucket = aws_s3_bucket.backups.id
  versioning_configuration {
    status = "Enabled"
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "backups" {
  bucket = aws_s3_bucket.backups.id
  rule {
    id     = "old-versions-and-incomplete-uploads"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days = 30
    }
    abort_incomplete_multipart_upload {
      days_after_initiation = 7
    }
    expiration {
      expired_object_delete_marker = true
    }
  }
  # pgBackRest expires complete backup chains after 30 days. A blanket S3
  # expiration of current objects could break incremental chains or WAL.
  depends_on = [aws_s3_bucket_versioning.backups]
}

data "aws_iam_policy_document" "backup_tls_only" {
  statement {
    sid       = "DenyInsecureTransport"
    effect    = "Deny"
    actions   = ["s3:*"]
    resources = [aws_s3_bucket.backups.arn, "${aws_s3_bucket.backups.arn}/*"]
    principals {
      type        = "*"
      identifiers = ["*"]
    }
    condition {
      test     = "Bool"
      variable = "aws:SecureTransport"
      values   = ["false"]
    }
  }
}

resource "aws_s3_bucket_policy" "backups" {
  bucket = aws_s3_bucket.backups.id
  policy = data.aws_iam_policy_document.backup_tls_only.json
}

resource "aws_iam_role" "postgres" {
  name               = "${local.name}-postgres"
  assume_role_policy = data.aws_iam_policy_document.ec2_assume_role.json
}

resource "aws_iam_role_policy_attachment" "postgres_ssm" {
  role       = aws_iam_role.postgres.name
  policy_arn = "arn:${data.aws_partition.current.partition}:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "postgres" {
  statement {
    sid       = "ReadOnlyTheRegionalBootstrapSecret"
    actions   = ["secretsmanager:GetSecretValue"]
    resources = [data.aws_secretsmanager_secret.postgres.arn]
  }
  statement {
    sid       = "ListBothBackupRepositories"
    actions   = ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"]
    resources = [for repository in var.backup_repositories : "arn:${data.aws_partition.current.partition}:s3:::${repository.bucket}"]
  }
  statement {
    sid = "MaintainCompleteBackupChains"
    actions = [
      "s3:GetObject", "s3:PutObject", "s3:DeleteObject",
      "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts",
    ]
    resources = [for repository in var.backup_repositories : "arn:${data.aws_partition.current.partition}:s3:::${repository.bucket}/*"]
  }
}

resource "aws_iam_role_policy" "postgres" {
  name   = "bootstrap-and-backup"
  role   = aws_iam_role.postgres.id
  policy = data.aws_iam_policy_document.postgres.json
}

resource "aws_iam_instance_profile" "postgres" {
  name = "${local.name}-postgres"
  role = aws_iam_role.postgres.name
}

resource "aws_instance" "postgres" {
  for_each = local.peers

  ami                         = data.aws_ssm_parameter.postgres_ami.value
  instance_type               = var.postgres_instance_type
  availability_zone           = var.availability_zones[each.value.index]
  subnet_id                   = aws_subnet.data[var.availability_zones[each.value.index]].id
  private_ip                  = each.value.ip
  associate_public_ip_address = false
  vpc_security_group_ids      = [aws_security_group.postgres.id]
  iam_instance_profile        = aws_iam_instance_profile.postgres.name
  ebs_optimized               = true
  user_data_replace_on_change = true

  metadata_options {
    http_endpoint               = "enabled"
    http_tokens                 = "required"
    http_put_response_hop_limit = 1
  }

  root_block_device {
    volume_type           = "gp3"
    volume_size           = 80
    encrypted             = true
    delete_on_termination = true
  }

  dynamic "ebs_block_device" {
    for_each = local.prod ? [] : [1]
    content {
      device_name           = "/dev/sdf"
      volume_type           = "gp3"
      volume_size           = var.postgres_dev_data_gib
      iops                  = 3000
      throughput            = 250
      encrypted             = true
      delete_on_termination = false
    }
  }

  user_data = templatefile("${path.module}/postgres-cloud-init.yaml.tftpl", {
    bootstrap_gzip = base64gzip(file("${path.module}/../../../postgres/bootstrap.sh"))
    node_config = base64encode(jsonencode({
      environment           = var.environment
      region                = var.region
      cluster_role          = var.cluster_role
      node_name             = each.value.name
      private_ip            = each.value.ip
      postgres_peers        = var.postgres_peers
      backup_repositories   = var.backup_repositories
      secret_arn            = data.aws_secretsmanager_secret.postgres.arn
      expected_data_devices = local.prod ? 8 : 1
      storage_mode          = local.prod ? "instance-store-raid10" : "gp3"
    }))
  })

  tags = merge(var.tags, { Name = each.value.name, Role = "postgresql" })

  depends_on = [
    aws_iam_role_policy.postgres,
    aws_iam_role_policy_attachment.postgres_ssm,
    aws_s3_bucket_policy.backups,
    aws_s3_bucket_server_side_encryption_configuration.backups,
    aws_route.nat,
  ]
}
