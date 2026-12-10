variable "aws_region" {
  description = "AWS region to deploy the cluster in"
  type        = string
  default     = "ap-south-2"
}

variable "cluster_name" {
  description = "Name prefix and Consul auto-join tag value"
  type        = string
  default     = "gocredit-nomad"
}

variable "instance_type" {
  description = "EC2 instance type for each Nomad/Consul/Patroni node"
  type        = string
  default     = "t3.medium"
}

variable "allowed_cidr" {
  description = "CIDR block allowed to access SSH, Nomad UI, Consul UI, and Postgres"
  type        = string
  default     = "0.0.0.0/0"
}
