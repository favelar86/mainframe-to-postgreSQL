output "bucket" {
  value = aws_s3_bucket.entrada.bucket
}

output "db_address" {
  value = aws_db_instance.postgres.address
}

output "db_port" {
  value = aws_db_instance.postgres.port
}
