terraform {
  required_version = ">= 1.8.0"
  # One state per jump box: .state/jumpboxes/<name>/terraform.tfstate, given with -backend-config=path=... by
  # tools/jumpbox.{ps1,sh} (bootstrap from a workstation) and by roles/jumpbox (from the toolbox afterwards).
  backend "local" {}
  required_providers {
    vsphere = {
      source  = "vmware/vsphere"
      version = "2.17.1"
    }
  }
}

provider "vsphere" {
  vsphere_server       = local.vs.server
  user                 = var.vsphere_user
  password             = var.vsphere_password
  allow_unverified_ssl = local.vs.insecure
}
