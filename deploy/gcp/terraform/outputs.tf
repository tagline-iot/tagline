output "external_ip" {
  value = google_compute_address.ip.address
}

output "instance_name" {
  value = google_compute_instance.vm.name
}

output "zone" {
  value = var.zone
}

output "ssh_user" {
  value = var.ssh_user
}

output "ssh_command" {
  value = "ssh ${var.ssh_user}@${google_compute_address.ip.address}"
}

output "gcloud_ssh_command" {
  value = "gcloud compute ssh ${google_compute_instance.vm.name} --zone ${var.zone} --project ${var.project_id}"
}

output "web_url" {
  value = "http://${google_compute_address.ip.address}:8080"
}

output "lns_udp_endpoint" {
  value = "${google_compute_address.ip.address}:1700/udp"
}

output "admin_tunnel_command" {
  value = "ssh -N -L 9080:127.0.0.1:9080 ${var.ssh_user}@${google_compute_address.ip.address}"
}
