# A Docker jump box on vSphere: one VM from the pinned Ubuntu cloud-image OVA, configured on first boot by cloud-init
# (user-data.yaml.tftpl through the OVA's vApp properties). Everything comes from jumpboxes/<name>.yaml.
locals {
  raw = yamldecode(file(var.config_file))
  j = merge({
    user                = "ocpadmin"
    extra_ips           = []
    ssh_authorized_keys = []
  }, local.raw)
  vs = merge({ insecure = true, resource_pool = "", thin_disks = true }, local.raw.vsphere)
  vm = merge({ name = local.raw.name, cpus = 4, memory_mb = 16384, disk_gb = 100 }, try(local.raw.vm, {}))

  mac       = lower(local.j.mac)
  addresses = concat([local.j.ip], local.j.extra_ips)
  subnet    = cidrhost("${local.j.ip}/${local.j.prefix}", 0)
  ssh_keys  = distinct(concat(local.j.ssh_authorized_keys, [trimspace(file(var.toolbox_pubkey_file))]))
  pool_id   = local.vs.resource_pool != "" ? data.vsphere_resource_pool.pool[0].id : data.vsphere_compute_cluster.cluster.resource_pool_id

  user_data = templatefile("${path.module}/user-data.yaml.tftpl", {
    hostname        = local.j.hostname
    search_domain   = local.j.search_domain
    user            = local.j.user
    ssh_keys        = local.ssh_keys
    mac             = local.mac
    addresses       = local.addresses
    prefix          = local.j.prefix
    gateway         = local.j.gateway
    dns_servers     = local.j.dns_servers
    packages        = local.j.docker.packages
    suite           = local.j.docker.suite
    gpg_fingerprint = local.j.docker.gpg_fingerprint
  })

  # The OVF's own network name in Canonical's cloud-image OVA, mapped onto vsphere.network.
  ovf_network = "VM Network"

  # Config checks, reported before anything is looked up in vCenter.
  checks = {
    "name and hostname must be DNS labels" = alltrue([for v in [local.raw.name, local.j.hostname] :
    can(regex("^[a-z0-9]([-a-z0-9]*[a-z0-9])?$", v))])
    "mac must be in vSphere's manual range 00:50:56:00:00:00-00:50:56:3f:ff:ff" = can(regex("^00:50:56:[0-3][0-9a-f]:[0-9a-f]{2}:[0-9a-f]{2}$", local.mac))
    "ip, extra_ips and gateway must be in the same ip/prefix network" = alltrue([for a in concat(local.addresses, [local.j.gateway]) :
    cidrhost("${a}/${local.j.prefix}", 0) == local.subnet])
    "ip and extra_ips must be unique, and the gateway none of them" = length(distinct(local.addresses)) == length(local.addresses) && !contains(local.addresses, local.j.gateway)
    "image.sha256 must be 64 hex digits and image.url an .ova"      = can(regex("^[0-9a-f]{64}$", lower(local.j.image.sha256))) && endswith(local.j.image.url, ".ova")
    "every docker.packages entry needs a pinned version"            = length(local.j.docker.packages) > 0 && alltrue([for v in values(local.j.docker.packages) : v != ""])
    "vm.cpus, vm.memory_mb and vm.disk_gb must be positive"         = local.vm.cpus > 0 && local.vm.memory_mb > 0 && local.vm.disk_gb > 0
  }
}

data "vsphere_datacenter" "dc" {
  name = local.vs.datacenter

  lifecycle {
    precondition {
      condition     = alltrue(values(local.checks))
      error_message = "${var.config_file}: ${join("; ", [for k, ok in local.checks : k if !ok])}"
    }
  }
}

data "vsphere_compute_cluster" "cluster" {
  name          = local.vs.cluster
  datacenter_id = data.vsphere_datacenter.dc.id
}

# The OVA is deployed through one host (the provider needs it to read the OVF).
data "vsphere_host" "host" {
  name          = local.vs.esxi_host
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_resource_pool" "pool" {
  count         = local.vs.resource_pool != "" ? 1 : 0
  name          = local.vs.resource_pool
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_datastore" "ds" {
  name          = local.vs.datastore
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_network" "net" {
  name          = local.vs.network
  datacenter_id = data.vsphere_datacenter.dc.id
}

data "vsphere_ovf_vm_template" "ova" {
  name              = local.vm.name
  disk_provisioning = local.vs.thin_disks ? "thin" : "thick"
  resource_pool_id  = local.pool_id
  datastore_id      = data.vsphere_datastore.ds.id
  host_system_id    = data.vsphere_host.host.id
  local_ovf_path    = var.ova_path
  ovf_network_map   = { (local.ovf_network) = data.vsphere_network.net.id }
}

resource "vsphere_virtual_machine" "jumpbox" {
  name             = local.vm.name
  folder           = local.vs.folder
  datacenter_id    = data.vsphere_datacenter.dc.id
  resource_pool_id = local.pool_id
  host_system_id   = data.vsphere_host.host.id
  datastore_id     = data.vsphere_datastore.ds.id

  guest_id  = data.vsphere_ovf_vm_template.ova.guest_id
  firmware  = data.vsphere_ovf_vm_template.ova.firmware
  scsi_type = data.vsphere_ovf_vm_template.ova.scsi_type
  num_cpus  = local.vm.cpus
  memory    = local.vm.memory_mb

  # Cloud-init does the work; nothing to wait for here (the callers wait for SSH and cloud-init).
  wait_for_guest_net_timeout = 0
  wait_for_guest_ip_timeout  = 0

  network_interface {
    network_id     = data.vsphere_network.net.id
    adapter_type   = "vmxnet3"
    use_static_mac = true
    mac_address    = local.mac
  }

  # The OVA's disk, grown to vm.disk_gb (cloud-init grows the filesystem on first boot).
  disk {
    label            = "disk0"
    size             = local.vm.disk_gb
    thin_provisioned = local.vs.thin_disks
  }

  # The OVF environment (vApp properties) reaches the guest on a CD-ROM.
  cdrom {
    client_device = true
  }

  ovf_deploy {
    local_ovf_path    = data.vsphere_ovf_vm_template.ova.local_ovf_path
    disk_provisioning = data.vsphere_ovf_vm_template.ova.disk_provisioning
    ovf_network_map   = data.vsphere_ovf_vm_template.ova.ovf_network_map
  }

  vapp {
    properties = {
      "instance-id" = local.vm.name
      "hostname"    = local.j.hostname
      "user-data"   = base64encode(local.user_data)
    }
  }

  # Cloud-init runs once: a later edit of the config or the template must never replace a working jump box.
  # Rebuild = destroy + create (playbooks/jumpbox.yml -e jumpbox_state=absent, from another jump box).
  lifecycle {
    ignore_changes = [vapp, ovf_deploy, host_system_id]
  }
}
