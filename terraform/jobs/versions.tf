terraform {
  required_version = ">= 1.5.0"

  required_providers {
    nomad = {
      source  = "hashicorp/nomad"
      version = "~> 2.3"
    }
    consul = {
      source  = "hashicorp/consul"
      version = "~> 2.21"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.6"
    }
  }
}

provider "nomad" {
  address   = var.nomad_addr
  secret_id = var.nomad_token
}

provider "consul" {
  address = var.consul_addr
}
