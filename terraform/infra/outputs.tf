output "node_public_ips" {
  description = "Public IP addresses of the 3 Nomad/Consul nodes"
  value       = aws_instance.node[*].public_ip
}

output "node_private_ips" {
  description = "Private IP addresses of the 3 Nomad/Consul nodes"
  value       = aws_instance.node[*].private_ip
}

output "node_ids" {
  description = "EC2 Instance IDs of the 3 nodes"
  value       = aws_instance.node[*].id
}

output "nomad_addr" {
  description = "Nomad HTTP API endpoint (node 1)"
  value       = "http://${aws_instance.node[0].public_ip}:4646"
}

output "consul_addr" {
  description = "Consul HTTP API endpoint (node 1)"
  value       = "http://${aws_instance.node[0].public_ip}:8500"
}

output "s3_bucket" {
  description = "S3 bucket name for pgBackRest backups and WAL archiving"
  value       = aws_s3_bucket.backups.bucket
}

output "aws_region" {
  description = "AWS region"
  value       = var.aws_region
}
