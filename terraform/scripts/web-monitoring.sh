#!/bin/bash
set -euo pipefail
# Run only on approved EKS worker nodes (AL2023 / containerd).
command -v dnf >/dev/null || { echo "Amazon Linux 2023/dnf required" >&2; exit 1; }
systemctl is-active --quiet containerd || { echo "containerd not running yet" >&2; exit 1; }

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
touch /var/log/webapp/containerd.log
chmod 0640 /var/log/webapp/containerd.log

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
            "file_path": "/var/log/containers/*___CONTAINER__-*.log",
            "log_group_name": "__APP_LOG_GROUP__",
            "log_stream_name": "{instance_id}",
            "timezone": "UTC"
          },
          {
            "file_path": "/var/log/webapp/containerd.log",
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

cat > /etc/systemd/system/container-runtime-log.service <<'RUNTIMEEOF'
[Unit]
Description=EKS Container Runtime (containerd/kubelet) Log Collector
After=systemd-journald.service
[Service]
Type=simple
ExecStart=/bin/bash -c 'journalctl --utc -u containerd.service -u kubelet.service -f -n 0 --no-pager -o short-iso >> /var/log/webapp/containerd.log 2>&1'
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
RUNTIMEEOF

cat > /etc/project-web-logrotate.conf <<'ROTATEEOF'
/var/log/webapp/containerd.log {
    daily
    maxsize 20M
    rotate 3
    compress
    missingok
    notifempty
    copytruncate
}
ROTATEEOF

cat > /etc/systemd/system/project-web-logrotate.service <<'ROTATESERVICE'
[Unit]
Description=Rotate project EKS runtime logs
[Service]
Type=oneshot
ExecStart=/usr/sbin/logrotate -s /var/lib/project-web-logrotate.status /etc/project-web-logrotate.conf
ROTATESERVICE

cat > /etc/systemd/system/project-web-logrotate.timer <<'ROTATETIMER'
[Unit]
Description=Check project EKS runtime log rotation hourly
[Timer]
OnCalendar=hourly
Persistent=true
[Install]
WantedBy=timers.target
ROTATETIMER

if [ ! -e /var/log/webapp/.initialized ]; then
    journalctl --utc -u containerd.service -u kubelet.service -n 200 --no-pager -o short-iso >> /var/log/webapp/containerd.log || true
    touch /var/log/webapp/.initialized
fi

systemctl daemon-reload
systemctl enable --now container-runtime-log.service project-web-logrotate.timer
systemctl restart container-runtime-log.service

retry /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl \
    -a fetch-config -m ec2 \
    -c file:/opt/aws/amazon-cloudwatch-agent/etc/cloudwatch-agent.json -s
systemctl enable amazon-cloudwatch-agent

for unit in amazon-cloudwatch-agent container-runtime-log.service project-web-logrotate.timer; do
    systemctl is-active --quiet "$unit"
done

echo "EKS Node Monitoring Setup Complete"
