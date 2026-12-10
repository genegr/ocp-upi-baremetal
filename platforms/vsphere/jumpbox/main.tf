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

  # No ip: DHCP (a throwaway box; a real jump box needs a fixed address, it carries the VIPs and other projects name
  # it). No mac: vSphere generates one. A static address needs the MAC: netplan matches the NIC by it.
  dhcp      = try(local.raw.ip, null) == null
  mac       = lower(try(local.raw.mac, ""))
  addresses = concat(try([local.raw.ip], []), local.j.extra_ips)
  # Opt-in extra NICs (e.g. a leg on a cluster VLAN the primary network can't reach), static only: matched by MAC, no
  # gateway (the default route stays on the primary NIC).
  extra_nics    = [for n in try(local.raw.extra_nics, []) : merge({ extra_ips = [] }, n, { mac = lower(try(n.mac, "")) })]
  all_addresses = concat(local.addresses, flatten([for n in local.extra_nics : concat([try(n.ip, "")], n.extra_ips)]))
  gateway       = try(local.j.gateway, "")
  subnet        = try(cidrhost("${local.j.ip}/${local.j.prefix}", 0), "")
  ssh_keys      = distinct(concat(local.j.ssh_authorized_keys, [trimspace(file(var.toolbox_pubkey_file))]))
  pool_id       = local.vs.resource_pool != "" ? data.vsphere_resource_pool.pool[0].id : data.vsphere_compute_cluster.cluster.resource_pool_id

  user_data = templatefile("${path.module}/user-data.yaml.tftpl", {
    hostname        = local.j.hostname
    search_domain   = local.j.search_domain
    user            = local.j.user
    ssh_keys        = local.ssh_keys
    dhcp            = local.dhcp
    mac             = local.mac
    addresses       = local.addresses
    prefix          = try(local.j.prefix, 0)
    gateway         = local.gateway
    dns_servers     = try(local.j.dns_servers, [])
    extra_nics      = [for n in local.extra_nics : { mac = n.mac, prefix = try(n.prefix, 0), addresses = concat([try(n.ip, "")], n.extra_ips) }]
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
    "mac, if set, must be in vSphere's manual range 00:50:56:00:00:00-00:50:56:3f:ff:ff" = local.mac == "" || can(regex("^00:50:56:[0-3][0-9a-f]:[0-9a-f]{2}:[0-9a-f]{2}$", local.mac))
    "a static ip needs mac, prefix, gateway and dns_servers"                             = local.dhcp || (local.mac != "" && local.subnet != "" && local.gateway != "" && length(try(local.j.dns_servers, [])) > 0)
    "extra_ips need a static ip (no VIPs on a DHCP jump box)"                            = !local.dhcp || length(local.j.extra_ips) == 0
    "ip, extra_ips and gateway must be in the same ip/prefix network" = local.dhcp || alltrue([for a in concat(local.addresses, [local.gateway]) :
    try(cidrhost("${a}/${local.j.prefix}", 0), "") == local.subnet])
    "ip and extra_ips must be unique, and the gateway none of them" = length(distinct(local.all_addresses)) == length(local.all_addresses) && !contains(local.all_addresses, local.gateway)
    "image.sha256 must be 64 hex digits and image.url an .ova"      = can(regex("^[0-9a-f]{64}$", lower(local.j.image.sha256))) && endswith(local.j.image.url, ".ova")
    "every docker.packages entry needs a pinned version"            = length(local.j.docker.packages) > 0 && alltrue([for v in values(local.j.docker.packages) : v != ""])
    "vm.cpus, vm.memory_mb and vm.disk_gb must be positive"         = local.vm.cpus > 0 && local.vm.memory_mb > 0 && local.vm.disk_gb > 0
    "extra_nics need a static primary ip"                           = !local.dhcp || length(local.extra_nics) == 0
    "every extra_nics entry needs network, a mac in vSphere's manual range (unique), ip and prefix, its addresses in ip/prefix" = alltrue([for n in local.extra_nics :
      try(n.network, "") != "" && can(regex("^00:50:56:[0-3][0-9a-f]:[0-9a-f]{2}:[0-9a-f]{2}$", n.mac)) && n.mac != local.mac &&
      alltrue([for a in concat([try(n.ip, "")], n.extra_ips) : try(cidrhost("${a}/${n.prefix}", 0), "") == try(cidrhost("${n.ip}/${n.prefix}", 0), "-")])
    ]) && length(distinct([for n in local.extra_nics : n.mac])) == length(local.extra_nics)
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

data "vsphere_network" "extra" {
  for_each      = toset([for n in local.extra_nics : n.network])
  name          = each.value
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

  # Cloud-init does the work; the callers wait for SSH and cloud-init. With DHCP the address is known only once the
  # guest reports it (VMware Tools): wait for it, it is the jumpbox output's ip.
  wait_for_guest_net_timeout = local.dhcp ? 20 : 0
  wait_for_guest_ip_timeout  = 0

  network_interface {
    network_id     = data.vsphere_network.net.id
    adapter_type   = "vmxnet3"
    use_static_mac = local.mac != ""
    mac_address    = local.mac != "" ? local.mac : null
  }

  dynamic "network_interface" {
    for_each = local.extra_nics
    content {
      network_id     = data.vsphere_network.extra[network_interface.value.network].id
      adapter_type   = "vmxnet3"
      use_static_mac = true
      mac_address    = network_interface.value.mac
    }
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
  # Rebuild = destroy + create (tools/jumpbox.{ps1,sh} --destroy from the workstation, never from the box itself).
  # The OVA's disk reads back io_share_count 1000 (shares level normal) against the default 0: an in-place update on
  # every plan, even right after one.
  lifecycle {
    ignore_changes = [vapp, ovf_deploy, host_system_id, disk[0].io_share_count]
  }
}
