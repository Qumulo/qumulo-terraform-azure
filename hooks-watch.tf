#Progress during `terraform apply`. A provider cannot stream text into the apply UI, but a
#local-exec provisioner can, and a resource with no dependency on the cluster runs
#concurrently with it: this terraform_data prints the VMs as they appear, the
#provisioner's status, and, when a pre_run/post_run hook is wired, the hook's
#"[<hook_name>] ..." lines from the VMs' boot-diagnostics serial logs.
#hooks_apply_watch = false opts out.
#
#It is replaced when an input that boots or rebuilds nodes changes (node_count, vm_type,
#zones, the images, cluster_version, the replace trigger), so a plan with nothing to boot
#shows no change for it.
#
#Terraform records the watch as done even when the cluster operation then fails, and the
#retry changes none of those inputs. So the watch leaves a note in .terraform when it
#starts, and hook_watch_settled, which runs only after the cluster operation succeeded,
#puts the note back to the value in state. A note that differs makes the next plan replace
#the watch. An automated run leaves no note, because a plan saved on one machine and
#applied on another would fail on it.
#
#In a Linux or macOS terminal the script moves to the background and this resource
#completes at once, so it neither adds "Still creating..." lines of its own nor holds up
#the apply. On Windows, and without a terminal, as in CI, it runs in the foreground. It
#never fails an apply that would otherwise succeed; see the script's header.

# The watch scripts exist as bash (Linux, macOS) and PowerShell (Windows) editions.
# hooks_watch_shell picks one; null detects Windows by its system directory, which no
# other platform has, and otherwise uses bash.
locals {
  hook_watch_shell = coalesce(var.hooks_watch_shell, fileexists("C:/Windows/System32/cmd.exe") ? "powershell" : "bash")
  hook_watch_programs = {
    bash       = { interpreter = ["bash"], script = "${path.module}/tools/hooks/apply-hook-watch.sh" }
    pwsh       = { interpreter = ["pwsh", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"], script = "${path.module}/tools/hooks/apply-hook-watch.ps1" }
    powershell = { interpreter = ["powershell", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File"], script = "${path.module}/tools/hooks/apply-hook-watch.ps1" }
  }
  hook_watch_interpreter = local.hook_watch_programs[local.hook_watch_shell].interpreter
  hook_watch_script      = local.hook_watch_programs[local.hook_watch_shell].script
  hook_watch_note        = "${path.root}/.terraform/hook-watch-${terraform.workspace}"
}

resource "terraform_data" "hook_watch" {
  count = var.hooks_apply_watch ? 1 : 0

  # Only inputs, never a timestamp: a stored value that differs between the boot apply and
  # the plan after it would show as a replacement on every plan that follows a boot.
  triggers_replace = [
    jsonencode({
      node_count        = var.node_count
      vm_type           = var.vm_type
      zones             = var.availability_zones
      replace           = var.node_replacement_when_changed
      custom_image_id   = var.custom_image_id
      marketplace_image = var.marketplace_image
      cluster_version   = var.cluster_version
    }),
    fileexists(local.hook_watch_note) ? file(local.hook_watch_note) : "",
  ]

  provisioner "local-exec" {
    interpreter = local.hook_watch_interpreter
    command     = local.hook_watch_script
    environment = {
      WATCH_NOTE             = local.hook_watch_note
      WATCH_RG               = local.resource_group_unique_name
      WATCH_SUBSCRIPTION     = var.azure_subscription_id
      WATCH_DEPLOYMENT       = var.deployment_name
      WATCH_TAGS             = join("|", local.hook_watch_tags)
      WATCH_APPCONFIG_SUFFIX = var.azure_environment == "usgovernment" ? "azure.us" : "io"
      WATCH_MAX_SECONDS      = 60 * (max(coalesce(var.provider_create_timeout_minutes, var.provider_timeout_minutes), coalesce(var.provider_update_timeout_minutes, var.provider_timeout_minutes)) + 5)
    }
  }
}

resource "terraform_data" "hook_watch_settled" {
  count      = var.hooks_apply_watch ? 1 : 0
  depends_on = [qumulo_filesystem_azure.cluster]

  triggers_replace = terraform_data.hook_watch[0].id

  provisioner "local-exec" {
    interpreter = local.hook_watch_interpreter
    command     = local.hook_watch_script
    on_failure  = continue
    environment = {
      WATCH_NOTE   = local.hook_watch_note
      WATCH_SETTLE = "1"
      WATCH_VALUE  = terraform_data.hook_watch[0].triggers_replace[1]
    }
  }
}
