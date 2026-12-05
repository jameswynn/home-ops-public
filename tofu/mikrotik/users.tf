resource "routeros_system_user_group" "this" {
  for_each = local.user_groups

  name   = each.key
  policy = each.value.policies
}

resource "routeros_system_user" "this" {
  for_each = local.users

  name    = each.key
  group   = each.value.group
  address = each.value.address
  comment = try(each.value.comment, null)

  depends_on = [routeros_system_user_group.this]

  lifecycle {
    # Passwords are held in Bitwarden and set out of band. Managing them here
    # would put credentials in state and risk rotating the one this module
    # authenticates with.
    ignore_changes = [password]
  }
}

# Public half only; the private key is the mikrotik-backup-secret SOPS file in
# core/networking/mikrotik-backup. Rotating it means replacing both together.
resource "routeros_system_user_sshkeys" "backup" {
  user    = routeros_system_user.this["backup"].name
  key     = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIITVDY8ZnTxZ2esx9UMY//xGCeONOMuOUVurrWPr719v mikrotik-backup@k8s (#2322)"
  comment = "config backup CronJob (#2322)"
}

# Admin login keys for `wynnj`, an account that exists on the router but is not
# managed here. Same keys as public_ssh_keys in
# ansible/inventory/group_vars/all/os.yaml, minus wynnj@baldur-im: that one is
# ECDSA P-256 (immurok), a type RouterOS has refused to import as a user key.
# Having any key makes RouterOS refuse SSH password login for the user.
resource "routeros_system_user_sshkeys" "wynnj" {
  for_each = {
    "vizier-bw" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOfEP+L1QkmbG/62NJXeIpXir640LPfmn0JIYJEJG75h wynnj@vizier-bw"
    "baldur-bw" = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDkmOQcoCGZIKQuzpbOHqsoapiBsDVhj5G+OPWZZrn08 james@baldur-bw"
  }

  user    = "wynnj"
  key     = each.value
  comment = "${each.key} (Bitwarden)"
}
