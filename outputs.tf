output "alb_dns_name" {
  description = "Internal ALB hostname. Resolves to private IPs — reachable on-VPC/VPN only."
  value       = module.compute.alb_dns
}

output "ecs_cluster" { value = module.compute.cluster }
output "ecs_service" { value = module.compute.service }
output "ecr_repository_url" { value = module.image.repository_url }
output "codebuild_project" {
  description = "null when an external CI pipeline owns the build (create_codebuild=false)."
  value       = module.image.codebuild_project
}
output "rds_address" { value = module.data.address }

output "next_steps" {
  value = <<-EOT
    1. Build+push the image:   ${module.image.codebuild_project != null ? "run the '${module.image.codebuild_project}' CodeBuild project" : "your CI pipeline builds & pushes"} → ${module.image.repository_url}:<tag>
    2. Roll the service:       aws ecs update-service --cluster ${module.compute.cluster} --service ${module.compute.service} --force-new-deployment
    3. Set spend caps:         ./spend_caps.sh   (runtime gateway API — NOT managed by terraform)
    4. Sign in from on-VPC:    point Claude Code at http://${module.compute.alb_dns} (private-IP only; /login rejects public addresses)
  EOT
}
