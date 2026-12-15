output "instance_id" {
  value = aws_instance.app.id
}

output "public_ip" {
  value = aws_instance.app.public_ip
}

output "app_url" {
  value = "http://${aws_instance.app.public_ip}"
}

output "log_group" {
  value = aws_cloudwatch_log_group.app.name
}

output "deploy_role_arn" {
  description = "Set as the AWS_ROLE_ARN variable of the matching GitHub Environment."
  value       = aws_iam_role.deploy.arn
}
