#!/bin/bash
set -euo pipefail
# Run only on approved WEB nodes. This config replaces the active CWAgent config.
command -v dnf >/dev/null || { echo "Amazon Linux 2023/dnf required" >&2; exit 1; }
command -v docker >/dev/null || { echo "Docker is not installed yet" >&2; exit 1; }
systemctl is-active --quiet docker || { echo "Docker not running yet" >&2; exit 1; }
docker inspect __CONTAINER__ >/dev/null 2>&1 || { echo "WEB container not deployed yet" >&2; exit 1; }
retry() {
    local attempt
    for attempt in 1 2 3; do
        if "$@"; then return 0; fi
        echo "Attempt $attempt failed: $1" >&2
        if [ "$attempt" -lt 3 ]; then sleep 15; fi
    done
    return 1
}
retry dnf install -y amazon-cloudwatch-agent logrotate
install -d -m 0750 /var/log/webapp
install -d -m 0755 /opt/aws/amazon-cloudwatch-agent/etc
touch /var/log/webapp/application.log /var/log/webapp/docker.log
chmod 0640 /var/log/webapp/*.log
cat > /opt/aws/amazon-cloudwatch-agent/etc/cloudwatch-agent.json <<'CWEOF'
{
  "agent": {
    "metrics_collection_interval": 60,
    "run_as_user": "root"
  },
  "metrics": {
    "namespace": "CWAgent",
    "append_dimensions": {
      "InstanceId": "${aws:InstanceId}",
      "AutoScalingGroupName": "${aws:AutoScalingGroupName}"
    },
    "metrics_collected": {
      "mem": {
        "measurement": [
          "mem_used_percent"
        ],
        "metrics_collection_interval": 60
      },
      "disk": {
        "measurement": [
          "used_percent"
        ],
        "resources": [
          "/"
        ],
        "metrics_collection_interval": 60
      }
    }
  },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/var/log/webapp/application.log",
            "log_group_name": "__APP_LOG_GROUP__",
            "log_stream_name": "{instance_id}",
            "timestamp_format": "%Y-%m-%dT%H:%M:%S.%fZ",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/webapp/docker.log",
            "log_group_name": "__DOCKER_LOG_GROUP__",
            "log_stream_name": "{instance_id}",
            "timestamp_format": "%Y-%m-%dT%H:%M:%S%z",
            "timezone": "UTC"
          }
        ]
      }
    }
  }
}
CWEOF

cat > /etc/systemd/system/webapp-log.service <<'APPEOF'
[Unit]
Description=Web Application Log Collector
After=docker.service
Requires=docker.service
[Service]
Type=simple
ExecStart=/bin/bash -c 'docker logs -f --tail 0 --timestamps __CONTAINER__ >> /var/log/webapp/application.log 2>&1'
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
APPEOF

cat > /etc/systemd/system/docker-log.service <<'DOCKEREOF'
[Unit]
Description=Docker Daemon Log Collector
After=systemd-journald.service
[Service]
Type=simple
ExecStart=/bin/bash -c 'journalctl --utc -u docker.service -f -n 0 --no-pager -o short-iso >> /var/log/webapp/docker.log 2>&1'
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
DOCKEREOF

# Keep local logs bounded; CloudWatch retention is managed by Terraform.
cat > /etc/project-web-logrotate.conf <<'ROTATEEOF'
/var/log/webapp/application.log /var/log/webapp/docker.log {
    daily
    maxsize 20M
    rotate 3
    compress
    missingok
    notifempty
    copytruncate
}
ROTATEEOF
# Run hourly so maxsize is checked regularly.
cat > /etc/systemd/system/project-web-logrotate.service <<'ROTATESERVICE'
[Unit]
Description=Rotate project WEB logs
[Service]
Type=oneshot
ExecStart=/usr/sbin/logrotate -s /var/lib/project-web-logrotate.status /etc/project-web-logrotate.conf
ROTATESERVICE
cat > /etc/systemd/system/project-web-logrotate.timer <<'ROTATETIMER'
[Unit]
Description=Check project WEB log rotation hourly
[Timer]
OnCalendar=hourly
Persistent=true
[Install]
WantedBy=timers.target
ROTATETIMER

# Seed logs once, not every time this script is rerun.
if [ ! -e /var/log/webapp/.initialized ]; then
    if docker inspect __CONTAINER__ >/dev/null 2>&1; then
        docker logs --timestamps __CONTAINER__ >> /var/log/webapp/application.log 2>&1
    fi
    journalctl --utc -u docker.service --no-pager -o short-iso >> /var/log/webapp/docker.log
    touch /var/log/webapp/.initialized
fi
systemctl daemon-reload
systemctl enable --now webapp-log.service docker-log.service project-web-logrotate.timer
systemctl restart webapp-log.service docker-log.service
retry /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
    -a fetch-config -m ec2 \
    -c file:/opt/aws/amazon-cloudwatch-agent/etc/cloudwatch-agent.json -s
systemctl enable amazon-cloudwatch-agent
for unit in amazon-cloudwatch-agent webapp-log.service docker-log.service; do
    systemctl is-active --quiet "$unit"
done
echo "WEB Monitoring Setup Complete"
