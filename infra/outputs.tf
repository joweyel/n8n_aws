output "instance_id" {
  description = "EC2 instance id (used by the start/stop/connect scripts)."
  value       = aws_instance.n8n.id
}

output "availability_zone" {
  description = "AZ the instance and data volume live in."
  value       = var.availability_zone
}

output "n8n_url" {
  description = "Public n8n URL (served by ngrok)."
  value       = "https://${var.ngrok_domain}"
}

output "backup_bucket" {
  description = "S3 bucket holding flows/ and dumps/ backups."
  value       = aws_s3_bucket.backup.bucket
}

output "backup_kms_key_arn" {
  description = "Customer-managed KMS key used for backup encryption."
  value       = aws_kms_key.backup.arn
}

output "data_volume_id" {
  description = "Dedicated EBS data volume id (survives instance termination)."
  value       = aws_ebs_volume.data.id
}

output "connect_hint" {
  description = "How to open an admin shell without SSH."
  value       = "aws ssm start-session --target ${aws_instance.n8n.id} --region ${var.region}"
}
