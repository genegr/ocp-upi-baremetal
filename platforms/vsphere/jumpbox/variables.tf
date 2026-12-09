variable "config_file" {
  description = "Path to jumpboxes/<name>.yaml, the jump box config (the single source of truth for this module)."
  type        = string
}

variable "ova_path" {
  description = "Local path of the pinned OVA (image.url), already checked against image.sha256 by the caller."
  type        = string
}

variable "toolbox_pubkey_file" {
  description = "Public half of the toolbox SSH key (.state/ssh/id_ed25519.pub): always authorized on the jump box."
  type        = string
}

variable "vsphere_user" {
  type      = string
  sensitive = true
}

variable "vsphere_password" {
  type      = string
  sensitive = true
}
