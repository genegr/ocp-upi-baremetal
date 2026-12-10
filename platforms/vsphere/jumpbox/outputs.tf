output "jumpbox" {
  description = "What the callers need after an apply: where to reach the box and as whom."
  value = {
    name = local.vm.name
    uuid = vsphere_virtual_machine.jumpbox.uuid
    ip   = local.dhcp ? vsphere_virtual_machine.jumpbox.default_ip_address : local.j.ip
    dhcp = local.dhcp
    user = local.j.user
    fqdn = "${local.j.hostname}.${local.j.search_domain}"
  }
}

output "user_data" {
  description = "The rendered cloud-init (public keys only), e.g. for a deployment by hand in the vCenter UI."
  value       = local.user_data
}
