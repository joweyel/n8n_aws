variable "region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "eu-central-1"
}

variable "availability_zone" {
  description = "AZ for the instance and the (AZ-locked) data EBS volume. Must be in var.region."
  type        = string
  default     = "eu-central-1a"
}

variable "instance_type" {
  description = "EC2 instance type. t3.small (x86_64) is the default; t4g.small would need an arm64 AMI."
  type        = string
  default     = "t3.small"
}

variable "data_volume_size_gb" {
  description = "Size of the dedicated, encrypted EBS data volume that holds Postgres + n8n + Docker state."
  type        = number
  default     = 20
}

variable "root_volume_size_gb" {
  description = "Size of the root EBS volume (OS + base packages)."
  type        = number
  default     = 12
}

variable "ssm_prefix" {
  description = "SSM Parameter Store path prefix the stack's config/secrets live under."
  type        = string
  default     = "/n8n"
}

variable "backup_retention_days" {
  description = "Days after which S3 backup objects (flows/ and dumps/) expire."
  type        = number
  default     = 365
}

variable "backup_bucket_name" {
  description = "Globally-unique S3 bucket name for backups. Empty string => a name is generated from the account id."
  type        = string
  default     = ""
}

# ---- Stack config (non-secret; these become SSM String params / .env values) ----

variable "n8n_version" {
  description = "n8n + runner image tag (N8N_VERSION)."
  type        = string
  default     = "latest"
}

variable "postgres_user" {
  description = "Postgres superuser (POSTGRES_USER)."
  type        = string
  default     = "postgres"
}

variable "postgres_db" {
  description = "Database name (POSTGRES_DB)."
  type        = string
  default     = "n8n"
}

variable "postgres_non_root_user" {
  description = "Least-privilege DB user n8n connects as (POSTGRES_NON_ROOT_USER)."
  type        = string
  default     = "n8n"
}

variable "ngrok_domain" {
  description = "Reserved ngrok domain (NGROK_DOMAIN) that fronts n8n. Set this in terraform.tfvars."
  type        = string
  # No default on purpose: set your own reserved domain in terraform.tfvars.
  default     = "your-domain.ngrok-free.dev"
}

# ---- The only true manual secret ----

variable "ngrok_authtoken" {
  description = "ngrok account authtoken (NGROK_AUTHTOKEN). Put it in git-ignored terraform.tfvars; nothing can generate it."
  type        = string
  sensitive   = true
}

variable "tags" {
  description = "Tags applied to all resources."
  type        = map(string)
  default = {
    Project   = "n8n"
    ManagedBy = "terraform"
  }
}
