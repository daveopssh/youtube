data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)

  # Subnet layout: private (EKS nodes), public (load balancers), database (RDS)
  private_subnets = [
    for index, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, index)
  ]
  public_subnets = [
    for index, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, index + length(local.azs))
  ]
  database_subnets = [
    for index, _ in local.azs : cidrsubnet(var.vpc_cidr, 4, index + 2 * length(local.azs))
  ]

  tags = {
    Environment = "demo"
    Project     = "credentials-rotation"
    Terraform   = "true"
  }
}

################################################################################
# VPC
################################################################################

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets  = local.private_subnets
  public_subnets   = local.public_subnets
  database_subnets = local.database_subnets

  create_database_subnet_group = true

  enable_nat_gateway   = true
  single_nat_gateway   = true
  enable_dns_hostnames = true
  enable_dns_support   = true

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
  }
  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  tags = local.tags
}

################################################################################
# RDS (PostgreSQL) with a password managed and rotated by RDS + Secrets Manager
################################################################################

resource "aws_security_group" "db" {
  name_prefix = "${var.name}-db-"
  description = "PostgreSQL access from the private subnets (EKS nodes and pods)"
  vpc_id      = module.vpc.vpc_id

  tags = merge(local.tags, { Name = "${var.name}-db" })

  lifecycle {
    create_before_destroy = true
  }
}

resource "aws_vpc_security_group_ingress_rule" "db_from_private_subnets" {
  for_each = toset(local.private_subnets)

  security_group_id = aws_security_group.db.id
  description       = "PostgreSQL from private subnet ${each.value}"
  cidr_ipv4         = each.value
  ip_protocol       = "tcp"
  from_port         = 5432
  to_port           = 5432

  tags = local.tags
}

module "db" {
  source  = "terraform-aws-modules/rds/aws"
  version = "7.2.2"

  identifier = var.name

  engine                   = "postgres"
  engine_version           = "18"
  engine_lifecycle_support = "open-source-rds-extended-support-disabled"
  family                   = "postgres18" # DB parameter group
  major_engine_version     = "18"         # DB option group
  instance_class           = var.db_instance_class

  allocated_storage = 20
  storage_type      = "gp3"

  db_name  = var.db_name
  username = var.db_username
  port     = 5432

  # RDS generates the master password and stores it in Secrets Manager, so it
  # never appears in the configuration or in the state. The rotation resource
  # only sets the schedule; it does not rotate on creation.
  manage_master_user_password                       = true
  manage_master_user_password_rotation              = true
  master_user_password_rotate_immediately           = false
  master_user_password_rotation_schedule_expression = var.db_rotation_schedule

  multi_az               = false
  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.db.id]
  publicly_accessible    = false

  backup_retention_period = 1
  skip_final_snapshot     = true
  deletion_protection     = false
  apply_immediately       = true

  tags = local.tags
}

# Credentials of the application database user. OpenTofu only creates the empty
# secret: demo.sh generates the password, sets it in PostgreSQL and stores it
# here, so the value never reaches the OpenTofu state.
resource "aws_secretsmanager_secret" "app_db" {
  name                    = "${var.name}/app-db"
  description             = "Credentials of the application database user, written by demo.sh"
  recovery_window_in_days = 0

  tags = local.tags
}

################################################################################
# EKS platform
################################################################################

module "platform" {
  source = "git::https://github.com/daveopssh/platform.git?ref=58df39cd042e14e73befbe706370827be094b0b4"

  vpc_id              = module.vpc.vpc_id
  subnet_ids          = module.vpc.private_subnets
  aws_region          = var.aws_region
  environment         = "demo"
  cluster_name        = var.name
  project_name        = "credentials-rotation"
  route53_zone_name   = var.route53_zone_name
  cert_manager_email  = var.cert_manager_email
  allowed_cidr_blocks = var.allowed_cidr_blocks

  # External Secrets may only read the two database secrets.
  external_secrets_manager_arns = [
    module.db.db_instance_master_user_secret_arn,
    aws_secretsmanager_secret.app_db.arn,
  ]

  node_group_instance_types = ["t3.medium"]
  node_group_min_size       = 2
  node_group_desired_size   = 2
  node_group_max_size       = 2

  tags = local.tags
}

################################################################################
# Stakater Reloader: rolls Deployments when a Secret they reference changes
################################################################################

resource "helm_release" "reloader" {
  name             = "reloader"
  repository       = "https://stakater.github.io/stakater-charts"
  chart            = "reloader"
  version          = var.reloader_version
  namespace        = "reloader"
  create_namespace = true

  atomic          = true
  cleanup_on_fail = true
  wait            = true
  timeout         = 600

  values = [
    yamlencode({
      reloader = {
        # Only Secrets matter in this demo.
        ignoreConfigMaps       = true
        readOnlyRootFileSystem = true
      }
    })
  ]

  depends_on = [module.platform]
}
