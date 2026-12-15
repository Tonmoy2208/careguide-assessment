environment        = "production"
instance_type      = "t3.small"
log_retention_days = 30
log_level          = "INFO"
# TODO: lock down once there is an ALB
http_allowed_cidrs = ["0.0.0.0/0"]
github_repository  = "Tonmoy2208/careguide-assessment"
container_image    = "ghcr.io/tonmoy2208/careguide-assessment:latest"
