variable "aws_region" {
  description = "AWS region in which to create the demo resources"
  type        = string
  default     = "eu-west-1"
  nullable    = false
}

variable "aws_profile" {
  description = "AWS shared-config profile used for the demo"
  type        = string
  nullable    = false
}

variable "name" {
  description = "Name used for the VPC, the RDS instance and the EKS cluster"
  type        = string
  default     = "credentials-rotation"
  nullable    = false

  # The platform module derives IAM role name prefixes from the cluster name,
  # which limits it to 24 characters.
  validation {
    condition     = length(var.name) <= 24
    error_message = "name must be at most 24 characters (EKS platform module limit)."
  }
}

variable "vpc_cidr" {
  description = "IPv4 CIDR block for the demo VPC"
  type        = string
  default     = "10.43.0.0/16"
  nullable    = false
}

variable "allowed_cidr_blocks" {
  description = "CIDR blocks allowed to reach the public EKS API endpoint; open to the world by default because this is a short-lived demo, restrict it to your public IP as a /32 for anything longer-lived"
  type        = list(string)
  default     = ["0.0.0.0/0"]
  nullable    = false

  validation {
    condition     = length(var.allowed_cidr_blocks) > 0 && alltrue([for cidr in var.allowed_cidr_blocks : can(cidrhost(cidr, 0))])
    error_message = "At least one valid CIDR block must be provided."
  }
}

variable "route53_zone_name" {
  description = "Existing public Route53 zone required by the platform module (External DNS and cert-manager)"
  type        = string
  default     = "demo.daveops.sh"
  nullable    = false
}

variable "cert_manager_email" {
  description = "Email address used for the Let's Encrypt ACME account"
  type        = string
  default     = "admin@daveops.sh"
  nullable    = false
}

variable "db_name" {
  description = "Name of the initial database"
  type        = string
  default     = "demo"
  nullable    = false
}

variable "db_username" {
  description = "Master username of the RDS instance (the password is generated and managed by RDS in Secrets Manager)"
  type        = string
  default     = "dbadmin"
  nullable    = false
}

variable "db_instance_class" {
  description = "RDS instance class"
  type        = string
  default     = "db.t4g.small"
  nullable    = false
}

variable "db_rotation_schedule" {
  description = "Secrets Manager schedule expression (rate() or cron()) for the automatic master password rotation"
  type        = string
  default     = "rate(7 days)"
  nullable    = false
}

variable "reloader_version" {
  description = "Stakater Reloader Helm chart version"
  type        = string
  default     = "2.2.21"
  nullable    = false
}
