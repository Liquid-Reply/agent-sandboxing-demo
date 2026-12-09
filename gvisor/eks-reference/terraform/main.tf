data "aws_availability_zones" "available" {
  state = "available"
}

locals {
  azs = slice(data.aws_availability_zones.available.names, 0, 2)
}

module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "~> 6.8"

  name = var.name
  cidr = "10.0.0.0/16"
  azs  = local.azs

  private_subnets = ["10.0.0.0/19", "10.0.32.0/19"]
  public_subnets  = ["10.0.64.0/24", "10.0.65.0/24"]

  enable_nat_gateway = true
  single_nat_gateway = true

  public_subnet_tags  = { "kubernetes.io/role/elb" = 1 }
  private_subnet_tags = { "kubernetes.io/role/internal-elb" = 1 }
}

module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "~> 21.30"

  name               = var.name
  kubernetes_version = var.kubernetes_version

  endpoint_public_access                   = true
  endpoint_public_access_cidrs             = var.endpoint_public_access_cidrs
  enable_cluster_creator_admin_permissions = true

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  addons = {
    coredns    = {}
    kube-proxy = {}
    eks-pod-identity-agent = {
      before_compute = true
    }
    vpc-cni = {
      before_compute       = true
      configuration_values = jsonencode({ enableNetworkPolicy = "true" })
    }
  }

  eks_managed_node_groups = {
    system = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = ["t3.large"]
      min_size       = 1
      max_size       = 2
      desired_size   = 1
    }

    sandbox = {
      ami_type       = "AL2023_x86_64_STANDARD"
      instance_types = [var.sandbox_instance_type]
      min_size       = 1
      max_size       = var.sandbox_nodes_max
      desired_size   = 1

      labels = { workload = "sandbox" }
      taints = {
        sandbox = { key = "sandbox", value = "true", effect = "NO_SCHEDULE" }
      }

      metadata_options = {
        http_endpoint               = "enabled"
        http_tokens                 = "required"
        http_put_response_hop_limit = 1
      }

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 50
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }

      cloudinit_pre_nodeadm = [
        {
          content_type = "application/node.eks.aws"
          content      = <<-EOT
            ---
            apiVersion: node.eks.aws/v1alpha1
            kind: NodeConfig
            spec:
              containerd:
                config: |
                  [plugins."io.containerd.cri.v1.runtime".containerd.runtimes.runsc]
                    runtime_type = "io.containerd.runsc.v1"
          EOT
        },
        {
          content_type = "text/x-shellscript"
          content      = <<-EOT
            #!/bin/bash
            set -euo pipefail
            URL="https://storage.googleapis.com/gvisor/releases/release/${var.gvisor_release}/$(uname -m)"
            cd /tmp
            curl -fsSLO "$URL/gvisor.tar.bz2"
            curl -fsSLO "$URL/gvisor.tar.bz2.sha512"
            sha512sum -c gvisor.tar.bz2.sha512
            python3 -c 'import tarfile; tarfile.open("gvisor.tar.bz2").extractall("/usr/local/bin")'
            chmod a+rx /usr/local/bin/runsc /usr/local/bin/containerd-shim-runsc-v1
            rm -f gvisor.tar.bz2 gvisor.tar.bz2.sha512
          EOT
        }
      ]
    }
  }
}

resource "aws_ecr_repository" "images" {
  for_each = toset(["sandbox", "agent-backend"])

  name                 = "${var.name}/${each.key}"
  image_tag_mutability = "IMMUTABLE"
  force_delete         = true

  image_scanning_configuration {
    scan_on_push = true
  }
}
