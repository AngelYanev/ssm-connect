#!/bin/bash

set -euo pipefail

SCRIPT_NAME=$(basename "$0")

AWS_PROFILE_OPT="${AWS_PROFILE:-}"
AWS_REGION_OPT="${AWS_REGION:-}"
FILTER_STATE="running"
REGION_FROM_ARG=false
SSH_MODE=true # default to SSH via user's SSH config (ProxyCommand)
SSH_USER=""

usage() {
  cat <<USAGE
${SCRIPT_NAME} - interactively start an SSM session or SSH via ProxyCommand to an EC2 instance

Usage:
  ${SCRIPT_NAME} [-p profile|--profile profile] [-r region|--region region] [-a] [--ssm] [-u user|--user user]

Options:
  -p, --profile  AWS profile (defaults to \$AWS_PROFILE if set)
  -r, --region   AWS region. If not provided, you will be prompted to select one
  -a             List all instances (do not filter by state=running)
  --ssm          Force SSM shell (default is SSH via ~/.ssh/config ProxyCommand)
  -u, --user     SSH username override (defaults: ubuntu for Ubuntu, ec2-user otherwise)
  -h, --help     Show this help

Note:
  Selected profile/region are exported for the SSH ProxyCommand:
  AWS_PROFILE, AWS_REGION and AWS_DEFAULT_REGION.

Examples:
  ${SCRIPT_NAME}
  ${SCRIPT_NAME} -p prod -r eu-west-1
  ${SCRIPT_NAME} --ssm                        # force interactive SSM shell
  AWS_PROFILE=dev ${SCRIPT_NAME} --region eu-central-1
USAGE
}

# Parse short and long options
while [[ $# -gt 0 ]]; do
  case "$1" in
    -p|--profile)
      if [[ $# -lt 2 ]]; then echo "ERROR: missing value for $1" >&2; usage; exit 1; fi
      AWS_PROFILE_OPT="$2"; shift 2 ;;
    -r|--region)
      if [[ $# -lt 2 ]]; then echo "ERROR: missing value for $1" >&2; usage; exit 1; fi
      AWS_REGION_OPT="$2"; REGION_FROM_ARG=true; shift 2 ;;
    -a)
      FILTER_STATE=""; shift ;;
    --ssm)
      SSH_MODE=false; shift ;;
    -s|--ssh)
      SSH_MODE=true; shift ;;
    -u|--user)
      if [[ $# -lt 2 ]]; then echo "ERROR: missing value for $1" >&2; usage; exit 1; fi
      SSH_USER="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    --)
      shift; break ;;
    *)
      echo "Unknown option: $1" >&2; usage; exit 1 ;;
  esac
done

if ! command -v aws >/dev/null 2>&1; then
  echo "ERROR: aws CLI is required (https://aws.amazon.com/cli/)" >&2
  exit 1
fi

# Region selection: if user did not pass -r/--region, prompt to select
if [ "${REGION_FROM_ARG}" = false ]; then
  # Best-effort to get configured/default region to use as a hint in selector
  CONFIG_REGION=""
  if [ -n "${AWS_PROFILE_OPT}" ]; then
    CONFIG_REGION=$(aws configure get region --profile "${AWS_PROFILE_OPT}" 2>/dev/null || true)
  else
    CONFIG_REGION=$(aws configure get region 2>/dev/null || true)
  fi

  # Fetch available regions
  list_regions() {
    local describe_args=()
    if [ -n "${AWS_PROFILE_OPT}" ]; then
      describe_args+=("--profile" "${AWS_PROFILE_OPT}")
    fi
    # Use a safe default region for this global call if none is known
    local tmp_region=${AWS_REGION_OPT:-${CONFIG_REGION:-us-east-1}}
    describe_args+=("--region" "$tmp_region")
    aws ec2 describe-regions "${describe_args[@]}" --query 'Regions[].RegionName' --output text 2>/dev/null || true
  }

  regions=$(list_regions)
  if [ -z "${regions}" ]; then
    # Fallback list if API call fails
    regions="us-east-1\nus-west-2\neu-west-1\neu-central-1\neu-north-1\nap-south-1\nap-northeast-1\nap-southeast-1\nap-southeast-2"
  fi

  if command -v fzf >/dev/null 2>&1; then
    header="Select AWS region"
    [ -n "${CONFIG_REGION}" ] && header+=" (current: ${CONFIG_REGION})"
    AWS_REGION_OPT=$(printf "%s\n" ${regions} | tr ' ' '\n' | fzf --height=40% --reverse --prompt="Region: " --header="$header" --query="${CONFIG_REGION}")
  else
    echo "Select AWS region"; [ -n "${CONFIG_REGION}" ] && echo "(current: ${CONFIG_REGION})"
    IFS=$'\n' read -r -d '' -a region_arr < <(printf "%s\n" ${regions} | tr ' ' '\n' && printf '\0')
    i=1
    for r in "${region_arr[@]}"; do printf "%2d) %s\n" "$i" "$r"; i=$((i+1)); done
    printf "Select region [1-%d]: " $((i-1))
    read -r choice
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [ "$choice" -lt 1 ] || [ "$choice" -ge "$i" ]; then
      echo "Invalid selection" >&2; exit 1
    fi
    AWS_REGION_OPT=${region_arr[$((choice-1))]}
  fi
fi

if [ -z "${AWS_REGION_OPT}" ]; then
  echo "ERROR: AWS region not selected." >&2
  exit 1
fi

aws_args=("--region" "${AWS_REGION_OPT}")
if [ -n "${AWS_PROFILE_OPT}" ]; then
  aws_args+=("--profile" "${AWS_PROFILE_OPT}")
fi

filters=()
if [ -n "${FILTER_STATE}" ]; then
  filters+=("--filters" "Name=instance-state-name,Values=${FILTER_STATE}")
fi

# Query minimal, structured columns in tab-separated format
# Columns: InstanceId, Name, AZ, PrivateIp, State, PlatformDetails, ImageId
instances_ts=$(aws ec2 describe-instances \
  "${filters[@]}" \
  "${aws_args[@]}" \
  --query 'Reservations[].Instances[].[InstanceId, Tags[?Key==`Name`]|[0].Value, Placement.AvailabilityZone, PrivateIpAddress, State.Name, PlatformDetails, ImageId]' \
  --output text || true)

if [ -z "${instances_ts}" ]; then
  if [ -n "${FILTER_STATE}" ]; then
    echo "No EC2 instances found in region ${AWS_REGION_OPT} (state=${FILTER_STATE})." >&2
  else
    echo "No EC2 instances found in region ${AWS_REGION_OPT}." >&2
  fi
  exit 1
fi

header=$'InstanceId\tName\tAZ\tPrivateIp\tState\tPlatform\tImageId'
list=$"${header}
${instances_ts}"

formatted_list=$(printf "%s\n" "$list" | column -t -s $'\t')

select_line=""
if command -v fzf >/dev/null 2>&1; then
  select_line=$(printf "%s\n" "$formatted_list" | fzf --height=40% --reverse --with-nth=1,2,3,4,5,6 --header-lines=1 --prompt="Select instance: ")
else
  echo "ERROR: fzf not found; please install - https://github.com/junegunn/fzf" >&2
  exit 1
fi

# Extract fields
instance_id=$(printf "%s" "$select_line" | awk '{print $1}')
platform=$(printf "%s" "$select_line" | awk '{print $6}')
image_id=$(printf "%s" "$select_line" | awk '{print $7}')

if [ -z "${instance_id}" ] || [[ "$instance_id" == "InstanceId" ]]; then
  echo "No instance selected" >&2
  exit 1
fi

if [ "${SSH_MODE}" = true ]; then
  user="${SSH_USER}"
  # Ensure ProxyCommand inherits region/profile
  export AWS_PROFILE="${AWS_PROFILE_OPT:-}"
  export AWS_REGION="${AWS_REGION_OPT}"
  export AWS_DEFAULT_REGION="${AWS_REGION_OPT}"
  if [ -z "$user" ]; then
    # If platform is clearly Ubuntu, use ubuntu
    if printf "%s" "${platform}" | grep -qi "Ubuntu"; then
      user="ubuntu"
    else
      # Resolve default user via AMI name; if unknown, ask user to specify
      ami_name=$(aws ec2 describe-images "${aws_args[@]}" --image-ids "${image_id}" --query 'Images[0].Name' --output text 2>/dev/null || true)
      ami_name_lc=$(printf "%s" "${ami_name}" | tr '[:upper:]' '[:lower:]')
      if printf "%s" "${ami_name_lc}" | grep -q "ubuntu"; then
        user="ubuntu"
      elif printf "%s" "${ami_name_lc}" | grep -Eq "amazon linux|amzn|al2023|al2"; then
        user="ec2-user"
      else
        echo "ERROR: Could not determine SSH user from platform ('${platform}') or AMI name ('${ami_name}'). Use --user to specify (e.g. --user ubuntu)." >&2
        exit 1
      fi
    fi
  fi
  echo "Connecting with SSH via your ~/.ssh/config ProxyCommand to ${instance_id} as ${user}..."
  exec ssh "${user}@${instance_id}"
else
  echo "Starting SSM session to ${instance_id} in ${AWS_REGION_OPT}..."
  exec aws ssm start-session --target "${instance_id}" "${aws_args[@]}"
fi
