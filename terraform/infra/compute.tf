resource "tls_private_key" "ssh" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

resource "local_sensitive_file" "ssh_key" {
  content         = tls_private_key.ssh.private_key_pem
  filename        = "${path.module}/../../.secrets/aws-key.pem"
  file_permission = "0600"
}

resource "aws_key_pair" "cluster" {
  key_name   = "${var.cluster_name}-key-${random_id.bucket_suffix.hex}"
  public_key = tls_private_key.ssh.public_key_openssh
}

data "aws_ami" "ubuntu" {
  most_recent = true
  owners      = ["099720109477"] # Canonical

  filter {
    name   = "name"
    values = ["ubuntu/images/hvm-ssd-gp3/ubuntu-noble-24.04-amd64-server-*"]
  }

  filter {
    name   = "virtualization-type"
    values = ["hvm"]
  }
}

resource "aws_instance" "node" {
  count                       = 3
  ami                         = data.aws_ami.ubuntu.id
  instance_type               = var.instance_type
  subnet_id                   = aws_subnet.public[count.index % 2].id
  vpc_security_group_ids      = [aws_security_group.cluster.id]
  key_name                    = aws_key_pair.cluster.key_name
  iam_instance_profile        = aws_iam_instance_profile.node.name
  associate_public_ip_address = true

  root_block_device {
    volume_size           = 30
    volume_type           = "gp3"
    delete_on_termination = true
  }

  user_data = templatefile("${path.module}/templates/userdata.sh.tftpl", {
    cluster_name = var.cluster_name
    node_index   = count.index + 1
    aws_region   = var.aws_region
    s3_bucket    = aws_s3_bucket.backups.bucket
  })

  tags = {
    Name    = "${var.cluster_name}-node-${count.index + 1}"
    Cluster = var.cluster_name
    Role    = "nomad-consul-patroni"
  }
}
