output "public_ip" {
  value = oci_core_instance.vm.public_ip
}

output "ssh" {
  value = "ssh -i credentials/vm_ssh_key ubuntu@${oci_core_instance.vm.public_ip}"
}
