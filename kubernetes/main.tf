terraform {
  required_version = "~> 1.16.5"

  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.126.0"
    }
  }

  backend "local" {
    path = "/home/atlantis/.atlantis/infra-proxmox-k8s.tfstate"
  }
}

# Atlantis provides PROXMOX_VE_ENDPOINT, PROXMOX_VE_API_TOKEN and the cluster CA.
provider "proxmox" {}

locals {
  hosts = {
    proxmox01 = { index = 0, address = "192.168.0.240" }
    proxmox02 = { index = 1, address = "192.168.0.242" }
    proxmox03 = { index = 2, address = "192.168.0.243" }
  }
  roles = {
    controll = { id = 201, cores = 4, memory = 4096, disk = 32 }
    worker   = { id = 204, cores = 4, memory = 8192, disk = 48 }
  }
  nodes = merge([
    for host, placement in local.hosts : {
      for role, sizing in local.roles :
      format("k8s-%s%02d", role, placement.index) => merge(sizing, {
        vm_id = sizing.id + placement.index
        host  = host
        ip    = "10.2.1.${sizing.id + placement.index}"
      })
    }
  ]...)
  seed_name = "k8s-controll00"
  seed      = local.nodes[local.seed_name]
  vip       = "10.2.1.207"
}

moved {
  from = proxmox_virtual_environment_container.k8s["k8s-controll00"]
  to   = proxmox_virtual_environment_container.seed
}

# CT 201 is the bootstrap source for the existing cluster. Protect its root disk
# until there is a procedure to replace this control plane and rejoin it.
resource "proxmox_virtual_environment_container" "seed" {
  node_name             = local.seed.host
  vm_id                 = local.seed.vm_id
  description           = "Kubernetes on Proxmox EVPN, managed by Atlantis"
  tags                  = ["k8s-atlantis"]
  unprivileged          = false
  started               = false
  start_on_boot         = true
  environment_variables = {}

  console {
    enabled   = true
    tty_count = 2
    type      = "tty"
  }

  cpu {
    cores = local.seed.cores
  }

  memory {
    dedicated = local.seed.memory
    swap      = 0
  }

  disk {
    datastore_id  = "Ceph_RBD"
    size          = local.seed.disk
    mount_options = []
  }

  operating_system {
    template_file_id = "local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst"
    type             = "ubuntu"
  }

  initialization {
    hostname = local.seed_name
    ip_config {
      ipv4 {
        address = "${local.seed.ip}/16"
        gateway = "10.2.0.1"
      }
    }
  }

  network_interface {
    name     = "eth0"
    bridge   = "mainvm"
    mtu      = 1370
    firewall = false
  }

  lifecycle {
    prevent_destroy = true
    # Bootstrap manages features and startup. Proxmox does not report the source template on import.
    ignore_changes = [features, started, operating_system[0].template_file_id]
  }
}

resource "proxmox_virtual_environment_container" "k8s" {
  for_each = { for name, node in local.nodes : name => node if name != local.seed_name }

  node_name             = each.value.host
  vm_id                 = each.value.vm_id
  description           = "Kubernetes on Proxmox EVPN, managed by Atlantis"
  tags                  = ["k8s-atlantis"]
  unprivileged          = false
  started               = false
  start_on_boot         = true
  environment_variables = {}

  console {
    enabled   = true
    tty_count = 2
    type      = "tty"
  }

  cpu {
    cores = each.value.cores
  }

  memory {
    dedicated = each.value.memory
    swap      = 0
  }

  disk {
    datastore_id  = "Ceph_RBD"
    size          = each.value.disk
    mount_options = []
  }

  operating_system {
    template_file_id = "local:vztmpl/ubuntu-26.04-standard_26.04-1_amd64.tar.zst"
    type             = "ubuntu"
  }

  initialization {
    hostname = each.key
    ip_config {
      ipv4 {
        address = "${each.value.ip}/16"
        gateway = "10.2.0.1"
      }
    }
  }

  network_interface {
    name     = "eth0"
    bridge   = "mainvm"
    mtu      = 1370
    firewall = false
  }

  lifecycle {
    # Bootstrap manages features and startup. Proxmox does not report the source template on import.
    ignore_changes = [features, started, operating_system[0].template_file_id]
  }
}

resource "terraform_data" "kubeadm" {
  depends_on = [
    proxmox_virtual_environment_container.seed,
    proxmox_virtual_environment_container.k8s,
  ]

  triggers_replace = {
    for script in ["deploy.sh", "guest.sh", "pve-bootstrap.sh"] :
    script => filesha256("${path.module}/scripts/${script}")
  }

  lifecycle {
    replace_triggered_by = [
      proxmox_virtual_environment_container.seed,
      proxmox_virtual_environment_container.k8s,
    ]
  }

  provisioner "local-exec" {
    command     = "bash scripts/deploy.sh"
    working_dir = path.module

    environment = {
      PVE_HOSTS = join(" ", [for host in values(local.hosts) : host.address])
      K8S_VIP   = local.vip
    }
  }
}

output "kubernetes_api" {
  value = "https://${local.vip}:8443"
}

output "nodes" {
  value = { for name, node in local.nodes : name => { host = node.host, ip = node.ip, vm_id = node.vm_id } }
}
