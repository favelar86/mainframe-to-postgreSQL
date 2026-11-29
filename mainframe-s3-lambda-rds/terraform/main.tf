terraform {
  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 5.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "aws" {
  access_key = "test"
  secret_key = "test"
  region     = "us-east-1"

  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  s3_use_path_style           = true

  endpoints {
    s3     = var.endpoint
    rds    = var.endpoint
    lambda = var.endpoint
    iam    = var.endpoint
    sts    = var.endpoint
  }
}

# Bucket onde o mainframe deposita os arquivos CSV
resource "aws_s3_bucket" "entrada" {
  bucket        = var.bucket_name
  force_destroy = true
}

# Banco PostgreSQL (no MiniStack vira um container Postgres real)
resource "aws_db_instance" "postgres" {
  identifier          = "mainframe-db"
  engine              = "postgres"
  engine_version      = "15"
  instance_class      = "db.t3.micro"
  allocated_storage   = 20
  db_name             = "mainframe"
  username            = "admin"
  password            = var.db_password
  skip_final_snapshot = true
}
