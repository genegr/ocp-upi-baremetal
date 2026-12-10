variable "config_file" {
  description = "Path to jumpboxes/<name>.yaml, the jump box config (the single source of truth for this module)."
  type        = string
}

variable "ova_path" {
  description = "The pinned OVA (image.url), already checked against image.sha256 by the caller, as a path relative to this module (../../../.state/cache/<file>)."
  type        = string

  # The VM's state keeps this path and the provider checks the file on every plan: an absolute path breaks every plan
  # (destroy included) once the state moves from the workstation to the jump box, or from one jump box to another.
  validation {
    condition     = !startswith(var.ova_path, "/") && !can(regex("^[A-Za-z]:", var.ova_path))
    error_message = "ova_path must be relative to the module directory (../../../.state/cache/<file>), not absolute."
  }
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
