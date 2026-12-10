variable "nomad_addr" {
  description = "Nomad HTTP API address"
  type        = string
}

variable "nomad_token" {
  description = "Nomad ACL bootstrap/management token"
  type        = string
  sensitive   = true
}

variable "consul_addr" {
  description = "Consul HTTP API address"
  type        = string
}

variable "s3_bucket" {
  description = "S3 bucket for pgBackRest backups"
  type        = string
}

variable "aws_region" {
  description = "AWS region for S3"
  type        = string
}
