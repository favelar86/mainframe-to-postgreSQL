variable "endpoint" {
  description = "Endpoint do MiniStack visto pela sua máquina"
  type        = string
  default     = "http://localhost:4566"
}

variable "bucket_name" {
  type    = string
  default = "mainframe-input"
}

variable "db_password" {
  description = "Senha do banco (somente para uso local)"
  type        = string
  default     = "Senha12345"
  sensitive   = true
}

variable "lambda_s3_endpoint" {
  description = "Endpoint do S3 visto de DENTRO do container da Lambda. Deixe vazio na AWS real."
  type        = string
  default     = "http://ministack:4566"
}