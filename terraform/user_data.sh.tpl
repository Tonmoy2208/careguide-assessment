#!/bin/bash
# first boot: docker + deploy script + start the app
set -euxo pipefail

dnf install -y docker
systemctl enable --now docker

cat > /etc/app.env <<'ENVEOF'
APP_ENV=${app_env}
AWS_REGION=${region}
LOG_GROUP=${log_group}
LOG_LEVEL=${log_level}
PORT_HOST=80
ENVEOF
chmod 0644 /etc/app.env

# scripts/deploy.sh
echo "${deploy_script_b64}" | base64 -d > /usr/local/bin/deploy-core.sh
chmod 0755 /usr/local/bin/deploy-core.sh

# called by CI over SSM
cat > /usr/local/bin/deploy-app.sh <<'WRAP'
#!/usr/bin/env bash
set -a
. /etc/app.env
set +a
exec /usr/local/bin/deploy-core.sh "$@"
WRAP
chmod 0755 /usr/local/bin/deploy-app.sh

# image may not exist yet on first apply, CI will deploy it
/usr/local/bin/deploy-app.sh "${image}" || echo "initial deploy failed; waiting for CI deploy"
