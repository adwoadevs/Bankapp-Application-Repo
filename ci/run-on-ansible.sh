#!/bin/bash
# Runs a command on the Ansible server through SSM Run Command, waits for it to
# finish, prints its output and fails if the command failed. Used by the
# Jenkinsfile: Jenkins has no SSH access to any server.
#
# The command runs as ec2-user in the infrastructure repo, after pulling the
# latest playbooks from main. Example:
#   bash ci/run-on-ansible.sh "ansible-playbook ansible/deploy-app.yml -e target=stage -e app_version=1.0.7"
#
# Needs ANSIBLE_INSTANCE_ID, which Terraform sets on the Jenkins server.
set -euo pipefail

REGION="eu-west-3"
COMMAND="$1"

# What the Ansible server runs. Python builds the JSON for SSM, so any quotes
# in the command are escaped correctly.
SCRIPT="cd ~/bankapp-aws-cicd && git pull --ff-only --quiet && $COMMAND"
PARAMETERS="$(python3 -c 'import json, shlex, sys; print(json.dumps({"commands": ["runuser -l ec2-user -c " + shlex.quote(sys.argv[1])], "executionTimeout": ["1800"]}))' "$SCRIPT")"

COMMAND_ID="$(aws ssm send-command \
  --region "$REGION" \
  --instance-ids "$ANSIBLE_INSTANCE_ID" \
  --document-name AWS-RunShellScript \
  --comment "Jenkins ${JOB_NAME:-manual} build ${BUILD_NUMBER:-0}" \
  --parameters "$PARAMETERS" \
  --query Command.CommandId --output text)"

echo "Sent SSM command $COMMAND_ID to the Ansible server: $COMMAND"

# Check every 10 seconds, for up to 30 minutes, until the command has finished.
STATUS="Pending"
for attempt in $(seq 1 180); do
  sleep 10
  STATUS="$(aws ssm get-command-invocation --region "$REGION" \
    --command-id "$COMMAND_ID" --instance-id "$ANSIBLE_INSTANCE_ID" \
    --query Status --output text 2>/dev/null || echo Pending)"
  case "$STATUS" in
    Pending|InProgress|Delayed) ;;
    *) break ;;
  esac
done

# Show what the command printed, so it appears in the Jenkins log.
aws ssm get-command-invocation --region "$REGION" \
  --command-id "$COMMAND_ID" --instance-id "$ANSIBLE_INSTANCE_ID" \
  --query StandardOutputContent --output text
echo "----- errors (if any) -----"
aws ssm get-command-invocation --region "$REGION" \
  --command-id "$COMMAND_ID" --instance-id "$ANSIBLE_INSTANCE_ID" \
  --query StandardErrorContent --output text

echo "Result: $STATUS"
[ "$STATUS" = "Success" ]