output "load_balancer_dns_name" {
  description = "Namecheap CNAME: code -> this name."
  value       = aws_lb.this.dns_name
}
output "hostname" { value = local.hostname }
output "instance_id" { value = aws_instance.machine.id }
output "ecr_registry" {
  value = "${data.aws_caller_identity.current.account_id}.dkr.ecr.${data.aws_region.current.region}.amazonaws.com"
}
output "objects_bucket" { value = aws_s3_bucket.objects.bucket }
output "database_endpoint" { value = aws_db_instance.this.address }
output "target_group_arn" { value = aws_lb_target_group.api.arn }
output "parameter_names" {
  value = concat([for p in aws_ssm_parameter.secret : p.name], [aws_ssm_parameter.db_host.name])
}
