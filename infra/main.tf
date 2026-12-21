terraform {
  required_version = ">= 1.6"
  required_providers {
    aws    = { source = "hashicorp/aws", version = "~> 5.60" }
    random = { source = "hashicorp/random", version = "~> 3.6" }
  }
}

provider "aws" {
  region = var.region
  default_tags { tags = var.tags }
}

data "aws_caller_identity" "current" {}

# ------------------------------------------------------------------------------
# Network: reuse the default VPC + a default subnet in the chosen AZ.
# The instance gets a public IP for OUTBOUND only (ngrok, SSM, S3). The security
# group opens NO inbound ports, so the public IP is never reachable.
# ------------------------------------------------------------------------------
data "aws_vpc" "default" {
  default = true
}

data "aws_subnet" "selected" {
  vpc_id            = data.aws_vpc.default.id
  availability_zone = var.availability_zone
  default_for_az    = true
}

# Latest Amazon Linux 2023 (x86_64). For t4g.small switch this to an arm64 AMI.
data "aws_ami" "al2023" {
  most_recent = true
  owners      = ["amazon"]
  filter {
    name   = "name"
    values = ["al2023-ami-2023.*-x86_64"]
  }
  filter {
    name   = "state"
    values = ["available"]
  }
}

resource "aws_security_group" "n8n" {
  name_prefix = "n8n-"
  description = "n8n: no inbound (ngrok is outbound); all egress."
  vpc_id      = data.aws_vpc.default.id

  # No ingress block on purpose.

  egress {
    description = "All outbound (ngrok edge, SSM, S3, package mirrors)."
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  lifecycle { create_before_destroy = true }
}

# ------------------------------------------------------------------------------
# Secrets: Terraform generates the 4 that can be generated, and stores every
# stack value in SSM. The instance reads /n8n/* at boot. Generated values land
# in terraform.tfstate in plaintext (see README: keep state local/encrypted).
# ------------------------------------------------------------------------------
resource "random_password" "postgres" {
  length  = 32
  special = false
}

resource "random_password" "postgres_non_root" {
  length  = 32
  special = false
}

resource "random_password" "runner_auth" {
  length  = 40
  special = false
}

resource "random_password" "n8n_encryption_key" {
  length  = 48
  special = false
}

# SSM is encrypted with the AWS-managed key alias/aws/ssm (no extra cost).
data "aws_kms_alias" "ssm" {
  name = "alias/aws/ssm"
}

locals {
  # name-in-SSM => value. basename(name) becomes the .env KEY on the instance.
  ssm_params_secure = {
    "POSTGRES_PASSWORD"          = random_password.postgres.result
    "POSTGRES_NON_ROOT_PASSWORD" = random_password.postgres_non_root.result
    "RUNNERS_AUTH_TOKEN"         = random_password.runner_auth.result
    "N8N_ENCRYPTION_KEY"         = random_password.n8n_encryption_key.result
    "NGROK_AUTHTOKEN"            = var.ngrok_authtoken
  }
  ssm_params_plain = {
    "POSTGRES_USER"          = var.postgres_user
    "POSTGRES_DB"            = var.postgres_db
    "POSTGRES_NON_ROOT_USER" = var.postgres_non_root_user
    "N8N_VERSION"            = var.n8n_version
    "NGROK_DOMAIN"           = var.ngrok_domain
  }
  backup_bucket_name = var.backup_bucket_name != "" ? var.backup_bucket_name : "n8n-backups-${data.aws_caller_identity.current.account_id}-${var.region}"
}

resource "aws_ssm_parameter" "secure" {
  for_each = local.ssm_params_secure
  name     = "${var.ssm_prefix}/${each.key}"
  type     = "SecureString"
  value    = each.value
}

resource "aws_ssm_parameter" "plain" {
  for_each = local.ssm_params_plain
  name     = "${var.ssm_prefix}/${each.key}"
  type     = "String"
  value    = each.value
}

# ------------------------------------------------------------------------------
# Backups: private S3 bucket, SSE-KMS (customer-managed key), timestamped keys,
# lifecycle expiry. The instance can WRITE but not READ (write-only IAM below).
# ------------------------------------------------------------------------------
resource "aws_kms_key" "backup" {
  description             = "n8n S3 backup encryption (CMK)."
  deletion_window_in_days = 7
  enable_key_rotation     = true
}

resource "aws_kms_alias" "backup" {
  name          = "alias/n8n-backup"
  target_key_id = aws_kms_key.backup.key_id
}

resource "aws_s3_bucket" "backup" {
  bucket = local.backup_bucket_name
}

resource "aws_s3_bucket_public_access_block" "backup" {
  bucket                  = aws_s3_bucket.backup.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm     = "aws:kms"
      kms_master_key_id = aws_kms_key.backup.arn
    }
    bucket_key_enabled = true
  }
}

resource "aws_s3_bucket_lifecycle_configuration" "backup" {
  bucket = aws_s3_bucket.backup.id
  rule {
    id     = "expire-backups"
    status = "Enabled"
    filter {} # whole bucket
    expiration { days = var.backup_retention_days }
    abort_incomplete_multipart_upload { days_after_initiation = 7 }
  }
}

# ------------------------------------------------------------------------------
# IAM: instance role. SSM Session Manager admin + read secrets + write-only S3.
# ------------------------------------------------------------------------------
data "aws_iam_policy_document" "assume" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["ec2.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "n8n" {
  name_prefix        = "n8n-"
  assume_role_policy = data.aws_iam_policy_document.assume.json
}

# Admin without SSH, via Session Manager.
resource "aws_iam_role_policy_attachment" "ssm_core" {
  role       = aws_iam_role.n8n.name
  policy_arn = "arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore"
}

data "aws_iam_policy_document" "n8n_inline" {
  # Read the stack's own parameters only.
  statement {
    sid       = "ReadN8nParams"
    actions   = ["ssm:GetParametersByPath", "ssm:GetParameters", "ssm:GetParameter"]
    resources = ["arn:aws:ssm:${var.region}:${data.aws_caller_identity.current.account_id}:parameter${var.ssm_prefix}/*"]
  }
  # Decrypt those SecureString params (AWS-managed SSM key).
  statement {
    sid       = "DecryptSsmParams"
    actions   = ["kms:Decrypt"]
    resources = [data.aws_kms_alias.ssm.target_key_arn]
  }
  # Write-only to the backup bucket: no GetObject, no ListBucket.
  statement {
    sid       = "WriteBackups"
    actions   = ["s3:PutObject"]
    resources = ["${aws_s3_bucket.backup.arn}/*"]
  }
  # Encrypt (but not decrypt) with the backup CMK, for SSE-KMS uploads.
  statement {
    sid       = "EncryptBackups"
    actions   = ["kms:GenerateDataKey", "kms:Encrypt"]
    resources = [aws_kms_key.backup.arn]
  }
}

resource "aws_iam_role_policy" "n8n_inline" {
  name_prefix = "n8n-"
  role        = aws_iam_role.n8n.id
  policy      = data.aws_iam_policy_document.n8n_inline.json
}

resource "aws_iam_instance_profile" "n8n" {
  name_prefix = "n8n-"
  role        = aws_iam_role.n8n.name
}

# ------------------------------------------------------------------------------
# Data volume: dedicated, encrypted, AZ-locked. Survives instance termination;
# prevent_destroy guards against accidental `terraform destroy` data loss.
# ------------------------------------------------------------------------------
resource "aws_ebs_volume" "data" {
  availability_zone = var.availability_zone
  size              = var.data_volume_size_gb
  type              = "gp3"
  encrypted         = true

  tags = { Name = "n8n-data" }

  lifecycle { prevent_destroy = true } # guards the data volume against accidental destroy
}

# ------------------------------------------------------------------------------
# Instance.
# ------------------------------------------------------------------------------
resource "aws_instance" "n8n" {
  ami                         = data.aws_ami.al2023.id
  instance_type               = var.instance_type
  subnet_id                   = data.aws_subnet.selected.id
  vpc_security_group_ids      = [aws_security_group.n8n.id]
  iam_instance_profile        = aws_iam_instance_profile.n8n.name
  associate_public_ip_address = true

  user_data = templatefile("${path.module}/templates/user-data.sh.tftpl", {
    compose_b64       = filebase64("${path.module}/../docker/docker-compose.yml")
    initdata_b64      = filebase64("${path.module}/../docker/init-data.sh")
    backup_b64        = filebase64("${path.module}/../docker/backup.sh")
    ssm_prefix        = var.ssm_prefix
    region            = var.region
    backup_bucket     = aws_s3_bucket.backup.bucket
    backup_kms_key_id = aws_kms_key.backup.arn
  })

  # Secrets/params must exist before the instance boots and reads them.
  depends_on = [aws_ssm_parameter.secure, aws_ssm_parameter.plain]

  root_block_device {
    volume_type           = "gp3"
    volume_size           = var.root_volume_size_gb
    encrypted             = true
    delete_on_termination = true
  }

  metadata_options {
    http_tokens   = "required" # IMDSv2 only
    http_endpoint = "enabled"
  }

  tags = { Name = "n8n" }

  # Changing user_data would otherwise force a replace; we rebuild deliberately.
  lifecycle { ignore_changes = [ami] }
}

resource "aws_volume_attachment" "data" {
  device_name = "/dev/sdf"
  volume_id   = aws_ebs_volume.data.id
  instance_id = aws_instance.n8n.id

  # Let the instance stop/start cleanly without forcing detach each time.
  stop_instance_before_detaching = true
}
