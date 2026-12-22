output "public_ip" {
  value = oci_core_instance.vm.public_ip
}

output "repo_ssh_url" {
  value = var.repo_ssh_url
}

output "ssh" {
  value = "ssh -i credentials/vm_ssh_key ubuntu@${oci_core_instance.vm.public_ip}"
}
