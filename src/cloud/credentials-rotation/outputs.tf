output "vpc_id" {
  description = "ID of the VPC created by this demo"
  value       = module.vpc.vpc_id
}

output "private_subnet_ids" {
  description = "Private subnet IDs used by the EKS nodes"
  value       = module.vpc.private_subnets
}

output "database_subnet_ids" {
  description = "Isolated subnet IDs used by the RDS instance"
  value       = module.vpc.database_subnets
}

output "db_instance_identifier" {
  description = "Identifier of the RDS instance"
  value       = module.db.db_instance_identifier
}

output "db_endpoint" {
  description = "RDS connection endpoint (host:port)"
  value       = module.db.db_instance_endpoint
}

output "db_address" {
  description = "RDS hostname"
  value       = module.db.db_instance_address
}

output "db_port" {
  description = "RDS port"
  value       = module.db.db_instance_port
}

output "db_name" {
  description = "Name of the initial database"
  value       = var.db_name
}

output "db_username" {
  description = "Master username of the RDS instance"
  value       = module.db.db_instance_username
  sensitive   = true
}

output "db_master_user_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the RDS master credentials; the secret is created and rotated by RDS"
  value       = module.db.db_instance_master_user_secret_arn
}

output "app_db_secret_arn" {
  description = "ARN of the Secrets Manager secret holding the application user credentials (written by demo.sh)"
  value       = aws_secretsmanager_secret.app_db.arn
}

output "app_db_secret_name" {
  description = "Name of the Secrets Manager secret holding the application user credentials"
  value       = aws_secretsmanager_secret.app_db.name
}

output "cluster_name" {
  description = "Name of the EKS cluster created by the platform module"
  value       = module.platform.cluster_name
}

output "cluster_endpoint" {
  description = "EKS Kubernetes API endpoint"
  value       = module.platform.cluster_endpoint
}

output "aws_region" {
  description = "AWS region containing the demo"
  value       = var.aws_region
}

output "aws_profile" {
  description = "AWS profile used by the demo"
  value       = var.aws_profile
}

output "kubeconfig_command" {
  description = "Command that configures kubectl for the demo cluster"
  value       = "aws eks update-kubeconfig --profile ${var.aws_profile} --region ${var.aws_region} --name ${module.platform.cluster_name}"
}

output "rotate_secret_command" {
  description = "Command that triggers an immediate rotation of the RDS master password"
  value       = "aws secretsmanager rotate-secret --profile ${var.aws_profile} --region ${var.aws_region} --secret-id ${module.db.db_instance_master_user_secret_arn}"
}
