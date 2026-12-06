#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# A host for recess-up.sh on AWS: one x86_64 .metal instance, which is bare metal, so the lab
# runs as it would on your own machine (no ALLOW_VIRTUALIZED_HOST).
#
#   up      create the instance (Debian 13, 300 GB gp3, SSH from your address only, no IAM
#           role, IMDSv2 with a hop limit of 1) and copy the installer onto it
#   ssh     SSH in, with the tunnel for signing in from this laptop
#   status  what exists
#   down    terminate the instance, delete its security group and key pair
#
# Needs the AWS CLI v2, signed in (`aws sts get-caller-identity` works), and an x86_64 .metal
# quota in the region (Service Quotas: "Running On-Demand Standard instances", in vCPUs: a
# c7i.metal-24xl is 96). Metal instances bill by the second while running: `down` when done.
#
# usage: install/cloud/aws.sh up | ssh | status | down
set -Eeuo pipefail
# shellcheck source=install/cloud/common.sh
. "$(dirname "$0")/common.sh"

LAB_NAME=${LAB_NAME:-recess-lab}
AWS_REGION=${AWS_REGION:-$(aws configure get region 2>/dev/null || true)}
# Any x86_64 .metal type with 64 GiB or more; check which the region offers with
#   aws ec2 describe-instance-type-offerings --filters Name=instance-type,Values='*.metal*'
INSTANCE_TYPE=${INSTANCE_TYPE:-c7i.metal-24xl}
DISK_GB=${DISK_GB:-300}
# A subnet in an availability zone that has the type (default: the default VPC's choice).
SUBNET_ID=${SUBNET_ID:-}
# Debian's own AMIs (the Debian cloud team's account).
DEBIAN_OWNER=136693071363

awsr() { aws --region "$AWS_REGION" --output text "$@"; }
tag_filter="Name=tag:recess-lab,Values=$LAB_NAME"

instance_id() {
  awsr ec2 describe-instances --filters "$tag_filter" \
    Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId' | awk '{print $1}'
}
address() { awsr ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].PublicIpAddress'; }
sg_id() { awsr ec2 describe-security-groups --filters "$tag_filter" --query 'SecurityGroups[0].GroupId' | sed 's/^None$//'; }

up() {
  need aws ssh scp curl
  [[ -n $AWS_REGION ]] || die "no region: set AWS_REGION"
  local id; id=$(instance_id)
  if [[ -z $id ]]; then
    local ami vpc sg cidr
    ami=$(awsr ec2 describe-images --owners "$DEBIAN_OWNER" \
      --filters 'Name=name,Values=debian-13-amd64-*' Name=architecture,Values=x86_64 Name=state,Values=available \
      --query 'sort_by(Images,&CreationDate)[-1].ImageId')
    [[ $ami == ami-* ]] || die "no Debian 13 AMI in $AWS_REGION"
    say "Debian 13: $ami, $INSTANCE_TYPE in $AWS_REGION"
    if ! awsr ec2 describe-key-pairs --key-names "$LAB_NAME" >/dev/null 2>&1; then
      awsr ec2 import-key-pair --key-name "$LAB_NAME" --public-key-material "fileb://$SSH_PUBKEY" \
        --tag-specifications "ResourceType=key-pair,Tags=[{Key=recess-lab,Value=$LAB_NAME}]" >/dev/null
    fi
    sg=$(sg_id)
    if [[ -z $sg ]]; then
      if [[ -n $SUBNET_ID ]]; then
        vpc=$(awsr ec2 describe-subnets --subnet-ids "$SUBNET_ID" --query 'Subnets[0].VpcId')
      else
        vpc=$(awsr ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId')
        [[ $vpc == vpc-* ]] || die "no default VPC in $AWS_REGION: set SUBNET_ID"
      fi
      sg=$(awsr ec2 create-security-group --group-name "$LAB_NAME" --vpc-id "$vpc" \
        --description "Recess lab: SSH only" \
        --tag-specifications "ResourceType=security-group,Tags=[{Key=recess-lab,Value=$LAB_NAME}]" \
        --query GroupId)
      cidr=$(ssh_cidr)
      awsr ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port 22 --cidr "$cidr" >/dev/null
      note "security group $sg: SSH from $cidr, nothing else"
    fi
    local net=(--security-group-ids "$sg")
    [[ -n $SUBNET_ID ]] && net+=(--subnet-id "$SUBNET_ID")
    # No instance profile: the lab needs no AWS permission. IMDSv2 with a hop limit of 1, so
    # nothing behind the host's NAT could use the metadata service even past recess-up.sh's
    # guard. The root volume is the lab's storage: Debian grows the filesystem at first boot.
    id=$(awsr ec2 run-instances --image-id "$ami" --instance-type "$INSTANCE_TYPE" \
      --key-name "$LAB_NAME" "${net[@]}" \
      --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
      --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$DISK_GB,VolumeType=gp3,DeleteOnTermination=true}" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=recess-lab,Value=$LAB_NAME},{Key=Name,Value=$LAB_NAME}]" \
      --query 'Instances[0].InstanceId')
    say "instance $id launched"
  else
    note "instance $id exists already"
  fi
  awsr ec2 wait instance-running --instance-ids "$id"
  local ip; ip=$(address "$id")
  [[ $ip =~ ^[0-9.]+$ ]] || die "instance $id has no public address (a subnet without auto-assign?)"
  # Debian's AMIs sign in as admin, with passwordless sudo.
  wait_ssh "admin@$ip"
  push "admin@$ip" "PROVIDER_NAME=$LAB_NAME"
  next_steps "$0" "admin@$ip"
}

down() {
  need aws
  local id sg; id=$(instance_id)
  if [[ -n $id ]]; then
    say "terminating $id"
    awsr ec2 terminate-instances --instance-ids "$id" >/dev/null
    awsr ec2 wait instance-terminated --instance-ids "$id"
  fi
  sg=$(sg_id)
  [[ -n $sg ]] && { awsr ec2 delete-security-group --group-id "$sg"; note "deleted security group $sg"; }
  awsr ec2 delete-key-pair --key-name "$LAB_NAME" >/dev/null 2>&1 && note "deleted key pair $LAB_NAME"
  say "nothing tagged recess-lab=$LAB_NAME is left"
}

status() {
  need aws
  awsr ec2 describe-instances --filters "$tag_filter" --output table \
    --query 'Reservations[].Instances[].[InstanceId,InstanceType,State.Name,PublicIpAddress,LaunchTime]'
}

case "${1:-}" in
  up) up ;;
  down) down ;;
  status) status ;;
  ssh)
    need aws ssh
    id=$(instance_id); [[ -n $id ]] || die "no instance tagged recess-lab=$LAB_NAME"
    tunnel "admin@$(address "$id")" ;;
  *) sed -n '5,18p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
