import boto3
import os
import json
from datetime import datetime, timezone, timedelta

EC2 = boto3.client("ec2")
SNS = boto3.client("sns")
VPC_ID = os.environ["VPC_ID"]
TOPIC = os.environ["SNS_TOPIC_ARN"]
POLICIES = json.loads(os.environ["SG_POLICIES"])

def check_violation(rule, group_id):
    if rule.get("IsEgress"):
        return None
    protocol = rule.get("IpProtocol")
    start = rule.get("FromPort", -1)
    end = rule.get("ToPort", -1)
    public = rule.get("CidrIpv4") == "0.0.0.0/0" or rule.get("CidrIpv6") == "::/0"
    ssh = protocol == "-1" or (protocol in ("tcp", "6") and start <= 22 <= end)
    if public and ssh:
        return "SSH 전체 IP 접근 허용"
    policy = POLICIES.get(group_id)
    if policy is not None:
        source = rule.get("ReferencedGroupInfo", {}).get("GroupId")
        allowed = any(protocol in ("tcp", "6") and start == p["port"] and end == p["port"] and source in p["source_sg_ids"] for p in policy["allowed"])
        if not allowed:
            return policy["label"] + " 비인가 접근 허용"
    return None

def send_alert(group, rule, violation, result, detail, error=None):
    event_time = detail.get("eventTime")
    if event_time:
        event_time = datetime.fromisoformat(event_time.replace("Z", "+00:00")).astimezone(timezone(timedelta(hours=9))).strftime("%Y-%m-%d %H:%M:%S KST")
    source = rule.get("CidrIpv4") or rule.get("CidrIpv6") or rule.get("ReferencedGroupInfo", {}).get("GroupId") or rule.get("PrefixListId") or "Unknown"
    message = {"보안 위반 유형": violation, "발생 시간": event_time, "변경 사용자": detail.get("userIdentity", {}).get("arn", "Unknown"), "API 작업": detail.get("eventName"), "VPC ID": group.get("VpcId"), "보안 그룹 이름": group.get("GroupName"), "보안 그룹 ID": group.get("GroupId"), "규칙 ID": rule.get("SecurityGroupRuleId"), "프로토콜": rule.get("IpProtocol"), "시작 포트": rule.get("FromPort"), "종료 포트": rule.get("ToPort"), "접근 소스": source, "자동 조치": "위반 인바운드 규칙 삭제", "조치 결과": result}
    if error:
        message["오류"] = str(error)
    print(json.dumps(message, ensure_ascii=False))
    SNS.publish(TopicArn=TOPIC, Subject=f"[SECURITY][{result}] SG Violation", Message=json.dumps(message, ensure_ascii=False, indent=2))

def lambda_handler(event, context):
    print(json.dumps(event, ensure_ascii=False))
    detail = event.get("detail", {})
    if detail.get("eventName") not in ("AuthorizeSecurityGroupIngress", "ModifySecurityGroupRules") or detail.get("errorCode"):
        return {"status": "Ignored event"}
    params = detail.get("requestParameters") or {}
    group_id = params.get("groupId") or params.get("GroupId") or (params.get("ModifySecurityGroupRulesRequest") or {}).get("GroupId")
    if not group_id:
        print("No security group ID found")
        return {"status": "No security group ID"}
    print(f"Target Security Group: {group_id}")
    group = EC2.describe_security_groups(GroupIds=[group_id])["SecurityGroups"][0]
    if group.get("VpcId") != VPC_ID:
        print("Outside project VPC")
        return {"status": "Outside project VPC"}
    removed = failed = 0
    # Snapshot pages before changing rules.
    rules = [rule for page in EC2.get_paginator("describe_security_group_rules").paginate(Filters=[{"Name": "group-id", "Values": [group_id]}]) for rule in page["SecurityGroupRules"]]
    for rule in rules:
        violation = check_violation(rule, group_id)
        if not violation:
            continue
        error = None
        try:
            EC2.revoke_security_group_ingress(GroupId=group_id, SecurityGroupRuleIds=[rule["SecurityGroupRuleId"]])
            removed += 1
            result = "SUCCESS"
        except Exception as exc:
            error = exc
            failed += 1
            result = "FAILED"
        send_alert(group, rule, violation, result, detail, error)
    result = {"status": "Completed", "security_group": group_id, "removed_rules": removed, "failed_rules": failed}
    print(json.dumps(result))
    return result
