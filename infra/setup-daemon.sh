#!/bin/bash
# Install the GitHub Actions self-hosted runner as a LaunchDaemon.
#
# ./svc.sh only installs a LaunchAgent, which starts when this user logs into
# the GUI. This writes /Library/LaunchDaemons/<label>.plist from the current
# user and runner directory, disables those LaunchAgents, and bootstraps the
# daemon. launchd starts it at boot once FileVault has been unlocked, whoever
# is at the console.
#
# Usage:
#   infra/setup-daemon.sh [--force] [runner-dir]
#
# runner-dir defaults to $HOME/actions-runner.
# Refuses to replace a running listener unless --force is given.

set -euo pipefail

if [[ "$(id -u)" -eq 0 ]]; then
  echo "Run this as the runner account. The script will sudo for the system plist." >&2
  exit 1
fi

force=0
runner_root="${HOME}/actions-runner"

for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    -*)
      echo "Unknown option: $arg" >&2
      echo "Usage: infra/setup-daemon.sh [--force] [runner-dir]" >&2
      exit 1
      ;;
    *) runner_root="$arg" ;;
  esac
done

runner_root=$(cd "$runner_root" && pwd)
runsvc="${runner_root}/runsvc.sh"
svc="${runner_root}/svc.sh"

if [[ ! -x "$runsvc" ]]; then
  echo "No runnable runsvc.sh at ${runsvc}" >&2
  exit 1
fi
if [[ ! -f "$svc" ]]; then
  echo "No svc.sh at ${svc}" >&2
  exit 1
fi

svc_name=$(sed -n 's/^SVC_NAME="\(.*\)"/\1/p' "$svc" | head -1)
if [[ -z "$svc_name" ]]; then
  echo "Could not read SVC_NAME from ${svc}" >&2
  exit 1
fi

user=$(id -un)
uid=$(id -u)
home=$HOME

if ps -axo command= | grep -F "${runner_root}/bin/Runner.Listener" | grep -v grep >/dev/null; then
  if [[ "$force" -ne 1 ]]; then
    echo "Runner.Listener is already running under ${runner_root}." >&2
    echo "Wait until the current job finishes, or rerun with --force to stop it." >&2
    exit 1
  fi
  echo "Stopping the running listener (--force)."
fi

xml_escape() {
  local s=$1
  s=${s//&/&amp;}
  s=${s//</&lt;}
  s=${s//>/&gt;}
  printf '%s' "$s"
}

agent_dir="${home}/Library/LaunchAgents"
disabled_dir="${home}/Library/LaunchAgents.disabled"
mkdir -p "$disabled_dir"

shopt -s nullglob
for plist in "$agent_dir"/actions.runner.*.plist; do
  if ! grep -F -q "$runsvc" "$plist"; then
    continue
  fi
  label=$(plutil -extract Label raw "$plist")
  echo "Disabling LaunchAgent ${label}"
  launchctl bootout "gui/${uid}/${label}" 2>/dev/null || true
  launchctl disable "gui/${uid}/${label}"
  mv "$plist" "${disabled_dir}/"
done
shopt -u nullglob

log_dir="${home}/Library/Logs/${svc_name}"
mkdir -p "$log_dir"

dest="/Library/LaunchDaemons/${svc_name}.plist"
tmp=$(mktemp)
trap 'rm -f "$tmp"' EXIT

cat >"$tmp" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>$(xml_escape "$svc_name")</string>
    <key>ProgramArguments</key>
    <array>
        <string>$(xml_escape "$runsvc")</string>
    </array>
    <key>UserName</key>
    <string>$(xml_escape "$user")</string>
    <key>WorkingDirectory</key>
    <string>$(xml_escape "$runner_root")</string>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>$(xml_escape "${log_dir}/stdout.log")</string>
    <key>StandardErrorPath</key>
    <string>$(xml_escape "${log_dir}/stderr.log")</string>
    <key>EnvironmentVariables</key>
    <dict>
        <key>ACTIONS_RUNNER_SVC</key>
        <string>1</string>
        <key>HOME</key>
        <string>$(xml_escape "$home")</string>
        <key>USER</key>
        <string>$(xml_escape "$user")</string>
    </dict>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>SessionCreate</key>
    <true/>
</dict>
</plist>
EOF

echo "Installing ${dest}"
sudo launchctl bootout "system/${svc_name}" 2>/dev/null || true
sudo cp "$tmp" "$dest"
sudo chown root:wheel "$dest"
sudo chmod 644 "$dest"
sudo launchctl bootstrap system "$dest"

echo "LaunchDaemon ${svc_name} is loaded for ${user}."
echo "It starts at boot after the disk is unlocked. iOS jobs still need a logged-in Aqua session."
echo "The old LaunchAgents were moved to ${disabled_dir}."
echo "Do not run ./svc.sh install or ./svc.sh start; that would register a second listener."
