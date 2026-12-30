terraform {
  required_version = "~> 1.16.5"

  required_providers {
    helm = {
      source  = "hashicorp/helm"
      version = "3.1.2"
    }
  }

  backend "local" {
    path = "/home/atlantis/.atlantis/infra-argocd.tfstate"
  }
}

provider "helm" {
  kubernetes = {
    config_path = "/home/atlantis/.atlantis/argocd/kubeconfig"
  }
}

resource "helm_release" "metallb" {
  name             = "metallb"
  namespace        = "metallb-system"
  create_namespace = true
  repository       = "https://metallb.github.io/metallb"
  chart            = "metallb"
  version          = "0.16.2"

  values = [yamlencode({
    frrk8s = {
      enabled = false
    }
  })]

  atomic  = true
  timeout = 600
}

resource "helm_release" "argocd" {
  name             = "argocd"
  namespace        = "argocd"
  create_namespace = true
  repository       = "https://argoproj.github.io/argo-helm"
  chart            = "argo-cd"
  version          = "10.20.14"
  values           = [file("${path.module}/values.yaml")]

  atomic  = true
  timeout = 600

  # Argo CD's values include MetalLB objects that require these CRDs.
  depends_on = [helm_release.metallb]
}
