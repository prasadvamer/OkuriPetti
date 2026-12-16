locals {
  # Git ignores this folder. README.md tells how to make the files in it.
  credentials = "${path.module}/credentials"

  shape     = "VM.Standard.A1.Flex"
  setup_dir = "/root/okuripetti-setup"

  # .env and devices.yaml in this folder are for production. Those in the project folder are for
  # development, and Terraform does not use them.
  setup_files = {
    "setup.sh"     = file("${path.module}/setup.sh")
    "env"          = file("${path.module}/.env")
    "devices.yaml" = file("${path.module}/devices.yaml")
    "deploy_key"   = file("${local.credentials}/git_deploy_key")
    "ts_auth_key"  = var.tailscale_auth_key
  }

  cloud_config = {
    write_files = [for name, content in local.setup_files : {
      path        = "${local.setup_dir}/${name}"
      permissions = "0600"
      encoding    = "b64"
      content     = base64encode(content)
    }]
    runcmd = [["bash", "${local.setup_dir}/setup.sh", var.repo_ssh_url]]
  }
}

data "oci_identity_availability_domains" "all" {
  compartment_id = var.tenancy_ocid
}

# With this shape, only ARM images are in the list. The newest one is first.
data "oci_core_images" "ubuntu" {
  compartment_id           = var.tenancy_ocid
  operating_system         = "Canonical Ubuntu"
  operating_system_version = "24.04"
  shape                    = local.shape
  sort_by                  = "TIMECREATED"
  sort_order               = "DESC"
}

resource "oci_core_instance" "vm" {
  compartment_id      = var.tenancy_ocid
  availability_domain = data.oci_identity_availability_domains.all.availability_domains[var.availability_domain_number - 1].name
  display_name        = "okuripetti"
  shape               = local.shape

  shape_config {
    ocpus         = var.ocpus
    memory_in_gbs = var.memory_gb
  }

  source_details {
    source_type             = "image"
    source_id               = data.oci_core_images.ubuntu.images[0].id
    boot_volume_size_in_gbs = var.boot_volume_gb
  }

  create_vnic_details {
    subnet_id        = oci_core_subnet.main.id
    assign_public_ip = true
  }

  instance_options {
    are_legacy_imds_endpoints_disabled = true
  }

  metadata = {
    ssh_authorized_keys = file("${local.credentials}/vm_ssh_key.pub")
    user_data           = base64encode("#cloud-config\n${yamlencode(local.cloud_config)}")
  }

  # These only matter at the first boot. Without this, a newer Ubuntu image or a change in .env
  # could replace the VM and delete the kept files.
  lifecycle {
    ignore_changes = [metadata, source_details[0].source_id]
  }
}
