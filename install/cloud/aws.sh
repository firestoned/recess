#!/usr/bin/env bash
# Copyright (c) 2026 Erick Bourgeois, Recess
# SPDX-License-Identifier: Apache-2.0
#
# A host for recess-up.sh on AWS: one x86_64 .metal instance, which is bare metal, so the lab
# runs as it would on your own machine (no ALLOW_VIRTUALIZED_HOST).
#
#   up      create the instance (Debian 13, 300 GB gp3, no IAM role, IMDSv2 with a hop limit
#           of 1) and copy the installer onto it. With TAILSCALE_AUTHKEY (recommended) it joins
#           your tailnet and no port is open; without, SSH is open to your address only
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
# Canada by default (ca-central-1); set AWS_REGION to choose another.
AWS_REGION=${AWS_REGION:-ca-central-1}
# Any x86_64 .metal type with 64 GiB or more; check which the region offers with
#   aws ec2 describe-instance-type-offerings --filters Name=instance-type,Values='*.metal*'
# Or, where a metal instance is over the account's vCPU quota, an 8th-generation Intel type
# with nested virtualisation (m8i.4xlarge: 16 vCPUs, 64 GiB): a VM, so recess-up.sh runs with
# ALLOW_VIRTUALIZED_HOST=true, as on Azure.
INSTANCE_TYPE=${INSTANCE_TYPE:-c7i.metal-24xl}
DISK_GB=${DISK_GB:-300}
# A subnet in an availability zone that has the type (default: the default VPC's choice).
SUBNET_ID=${SUBNET_ID:-}
# Debian's own AMIs (the Debian cloud team's account).
DEBIAN_OWNER=136693071363

metal() { [[ $INSTANCE_TYPE == *.metal* ]]; }
awsr() { aws --region "$AWS_REGION" --output text "$@"; }
tag_filter="Name=tag:recess-lab,Values=$LAB_NAME"

instance_id() {
  awsr ec2 describe-instances --filters "$tag_filter" \
    Name=instance-state-name,Values=pending,running,stopping,stopped \
    --query 'Reservations[].Instances[].InstanceId' | awk '{print $1}'
}
address() { awsr ec2 describe-instances --instance-ids "$1" --query 'Reservations[0].Instances[0].PublicIpAddress'; }
# host_address <instance>: the tailnet address when the host is on your tailnet, else its
# public one.
host_address() { tailnet_address "$LAB_NAME" 2>/dev/null | grep . || address "$1"; }
sg_id() { awsr ec2 describe-security-groups --filters "$tag_filter" --query 'SecurityGroups[0].GroupId' | sed 's/^None$//'; }

up() {
  need aws ssh scp curl
  [[ -n $AWS_REGION ]] || die "no region: set AWS_REGION"
  tailscale_ready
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
        --description "Recess lab: no inbound but SSH, or none with Tailscale" \
        --tag-specifications "ResourceType=security-group,Tags=[{Key=recess-lab,Value=$LAB_NAME}]" \
        --query GroupId)
      if [[ -n $TAILSCALE_AUTHKEY ]]; then
        note "security group $sg: no inbound rule (SSH over Tailscale)"
      else
        cidr=$(ssh_cidr)
        awsr ec2 authorize-security-group-ingress --group-id "$sg" --protocol tcp --port 22 --cidr "$cidr" >/dev/null
        note "security group $sg: SSH from $cidr, nothing else"
      fi
    fi
    local net=(--security-group-ids "$sg") cpu=()
    [[ -n $SUBNET_ID ]] && net+=(--subnet-id "$SUBNET_ID")
    metal || cpu=(--cpu-options NestedVirtualization=enabled)
    local ud=()
    if [[ -n $TAILSCALE_AUTHKEY ]]; then
      local udf; udf=$(mktemp); tailscale_userdata "$LAB_NAME" > "$udf"
      ud=(--user-data "file://$udf")
    fi
    # No instance profile: the lab needs no AWS permission. IMDSv2 with a hop limit of 1, so
    # nothing behind the host's NAT could use the metadata service even past recess-up.sh's
    # guard. The root volume is the lab's storage: Debian grows the filesystem at first boot.
    id=$(awsr ec2 run-instances --image-id "$ami" --instance-type "$INSTANCE_TYPE" \
      --key-name "$LAB_NAME" "${net[@]}" "${cpu[@]}" "${ud[@]}" \
      --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
      --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$DISK_GB,VolumeType=gp3,DeleteOnTermination=true}" \
      --tag-specifications "ResourceType=instance,Tags=[{Key=recess-lab,Value=$LAB_NAME},{Key=Name,Value=$LAB_NAME}]" \
      --query 'Instances[0].InstanceId')
    [[ -n ${udf:-} ]] && rm -f "$udf"
    say "instance $id launched"
  else
    note "instance $id exists already"
  fi
  awsr ec2 wait instance-running --instance-ids "$id"
  local ip
  if [[ -n $TAILSCALE_AUTHKEY ]]; then
    ip=$(wait_tailnet "$LAB_NAME")
  else
    ip=$(address "$id")
    [[ $ip =~ ^[0-9.]+$ ]] || die "instance $id has no public address (a subnet without auto-assign?)"
  fi
  # Debian's AMIs sign in as admin, with passwordless sudo.
  wait_ssh "admin@$ip"
  if metal; then
    push "admin@$ip" "PROVIDER_NAME=$LAB_NAME"
  else
    ssh "${ssh_opts[@]}" "admin@$ip" 'grep -qw vmx /proc/cpuinfo' \
      || die "the instance has no VT-x: $INSTANCE_TYPE does not offer nested virtualisation (c8i, m8i, r8i do)"
    push "admin@$ip" "PROVIDER_NAME=$LAB_NAME" "ALLOW_VIRTUALIZED_HOST=true"
  fi
  next_steps "$0" "admin@$ip"
}

down() {
  need aws
  local id sg; id=$(instance_id)
  if [[ -n $id ]]; then
    leave_tailnet "admin@$(host_address "$id")"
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
    tunnel "admin@$(host_address "$id")" ;;
  *) sed -n '5,/^# usage/p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
