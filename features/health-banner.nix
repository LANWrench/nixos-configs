{ config, pkgs, lib, ... }:

let
  flakeDir = import ../lib/flake-dir.nix;
in
{
  # Terminal status banner - shows service health on new terminal

  environment.systemPackages = [
    (pkgs.writeShellScriptBin "nixos-health" ''
      # Colors
      RED='\033[0;31m'
      GREEN='\033[0;32m'
      YELLOW='\033[1;33m'
      NC='\033[0m'
      BOLD='\033[1m'

      # Track daily display
      TRACK_FILE="/tmp/nixos-health-$(whoami)-$(date +%Y%m%d)"
      SHOW_DETAILED=false

      # Check if this is first run today
      if [ ! -f "$TRACK_FILE" ]; then
        SHOW_DETAILED=true
        touch "$TRACK_FILE"
        # Clean up old tracking files
        find /tmp -name "nixos-health-$(whoami)-*" -type f -mtime +1 -delete 2>/dev/null || true
      fi

      # Force detailed view if requested
      if [ "$1" = "--force" ] || [ "$1" = "-f" ]; then
        SHOW_DETAILED=true
      fi

      now=$(date +%s)

      # Last completed run of a service, falling back to its timer's last
      # trigger. Prints a unix epoch, or 0 if it has not run since boot.
      last_run_epoch() {
        local _ts _prop
        for _prop in InactiveEnterTimestamp ActiveEnterTimestamp; do
          _ts=$(systemctl show "$1" -p "$_prop" --value 2>/dev/null)
          if [ -n "$_ts" ] && [ "$_ts" != "n/a" ]; then
            if date -d "$_ts" +%s 2>/dev/null; then return; fi
          fi
        done
        _ts=$(systemctl show "$2" -p LastTriggerUSec --value 2>/dev/null)
        if [ -n "$_ts" ] && [ "$_ts" != "n/a" ]; then
          if date -d "$_ts" +%s 2>/dev/null; then return; fi
        fi
        echo 0
      }

      fmt_ago() {
        if [ "$1" -le 0 ]; then echo "never (since boot)"; return; fi
        local h=$(( (now - $1) / 3600 ))
        if [ "$h" -lt 1 ]; then
          echo "<1h ago"
        elif [ "$h" -lt 24 ]; then
          echo "''${h}h ago"
        else
          echo "$(( h / 24 ))d ago"
        fi
      }

      # Failed services - system and user
      mapfile -t failed_system < <(systemctl list-units --state=failed --plain --no-legend --no-pager 2>/dev/null | awk '{print $1}')
      mapfile -t failed_user < <(systemctl --user list-units --state=failed --plain --no-legend --no-pager 2>/dev/null | awk '{print $1}')
      # Crash loops: a unit with Restart= never reaches "failed" — between
      # attempts it sits in auto-restart (llama-cpp waits 5min there), so the
      # failed list alone reports a crash-looping service as healthy.
      _loop_states=auto-restart,failed-before-auto-restart
      mapfile -t looping_system < <(systemctl list-units --state=$_loop_states --plain --no-legend --no-pager 2>/dev/null | awk '{print $1}')
      mapfile -t looping_user < <(systemctl --user list-units --state=$_loop_states --plain --no-legend --no-pager 2>/dev/null | awk '{print $1}')
      # Units to point the hint commands at (failed first, then looping)
      problem_system=("''${failed_system[@]}" "''${looping_system[@]}")
      problem_user=("''${failed_user[@]}" "''${looping_user[@]}")
      failed_total=$(( ''${#problem_system[@]} + ''${#problem_user[@]} ))

      # Check for pending reboot: kernel of the current system generation
      # differs from the one we booted (uname -r always reports the booted
      # kernel, so compare the generation symlinks instead)
      reboot_needed=false
      current_kernel=$(readlink -f /run/current-system/kernel 2>/dev/null)
      booted_kernel=$(readlink -f /run/booted-system/kernel 2>/dev/null)
      if [ -n "$current_kernel" ] && [ "$current_kernel" != "$booted_kernel" ]; then
        reboot_needed=true
      fi

      # Backup / snapshot / auto-upgrade recency
      backup_epoch=$(last_run_epoch restic-backups-fullMachine.service restic-backups-fullMachine.timer)
      backup_status=$(fmt_ago "$backup_epoch")

      snap_epoch=$(last_run_epoch snapper-timeline.service snapper-timeline.timer)
      # Fallback: parse snapper list (user has access via ALLOW_USERS config)
      if [ "$snap_epoch" -eq 0 ]; then
        _snap_date=$(snapper -c home list 2>/dev/null | tail -1 | awk -F'│' '{gsub(/^[[:space:]]+|[[:space:]]+$/, "", $4); print $4}')
        if [ -n "$_snap_date" ]; then
          snap_epoch=$(date -d "$_snap_date" +%s 2>/dev/null || echo 0)
        fi
      fi
      snapshot_status=$(fmt_ago "$snap_epoch")

      upgrade_epoch=$(last_run_epoch nixos-upgrade.service nixos-upgrade.timer)
      upgrade_status=$(fmt_ago "$upgrade_epoch")
      upgrade_result=$(systemctl show nixos-upgrade.service -p Result --value 2>/dev/null)

      # Check for available flake updates (lock file older than 7 days)
      updates_available="unknown"
      _lock="${flakeDir}/flake.lock"
      if [ -f "$_lock" ]; then
        lock_days=$(( (now - $(stat -c %Y "$_lock" 2>/dev/null || echo "$now")) / 86400 ))
        if [ "$lock_days" -gt 7 ]; then
          updates_available="$lock_days days since last update"
        fi
      fi

      # Stable channel freshness. nixpkgs-stable.url is a hardcoded release
      # string (nixos-YY.MM) that `nix flake update` NEVER bumps, so an EOL pin
      # slips by silently. We figure out the current stable from today's date
      # rather than the network: NixOS releases YY.05 (~May) and YY.11 (~Nov)
      # each year. The one-month grace (Jun / Dec, not May / Nov) means we don't
      # nag the day a release drops, before its cache has settled.
      stable_behind=""
      flake_file="${flakeDir}/flake.nix"
      if [ -f "$flake_file" ]; then
        # Pull "26.05" out of:  nixpkgs-stable.url = "...nixos-26.05";
        pinned_release=$(grep -oP 'nixpkgs-stable\.url = "github:nixos/nixpkgs/nixos-\K[0-9]{2}\.[0-9]{2}' "$flake_file" | head -1)
        if [ -n "$pinned_release" ]; then
          year=$(date +%y)
          month=$(date +%-m)

          # Which stable release is current today?
          if [ "$month" -ge 12 ]; then
            current_release="$year.11"                 # December: this year's Nov release
          elif [ "$month" -ge 6 ]; then
            current_release="$year.05"                 # June-Nov: this year's May release
          else
            current_release="$(( 10#$year - 1 )).11"   # Jan-May: last year's Nov release
          fi

          # Compare as plain numbers: "26.05" -> 2605, "26.11" -> 2611.
          pinned_num=$(echo "$pinned_release" | tr -d '.')
          current_num=$(echo "$current_release" | tr -d '.')
          if [ "$pinned_num" -lt "$current_num" ]; then
            stable_behind="$pinned_release -> $current_release"
          fi
        fi
      fi

      # Hex hold-to-talk reminder (added 2026-12-29). niri 26.04 binds fire on
      # press only, so Hex's dictation key toggles. niri's press/release binds
      # land in 26.12 ("Since: 26.12" in its docs). Clears itself once the toggle
      # bind is gone from config.kdl. Delete this check after switching.
      niri_hold_ready=""
      _niri_kdl="${flakeDir}/desktops/niri/config.kdl"
      if command -v niri >/dev/null 2>&1 && [ -f "$_niri_kdl" ] \
        && grep -q '"hex" "dictation" "toggle"' "$_niri_kdl"; then
        # "niri 26.12.1 (Nixpkgs)" -> 26.12 -> 2612
        _niri_ver=$(niri --version 2>/dev/null | awk '{print $2}' | cut -d. -f1,2)
        _niri_num=$(echo "$_niri_ver" | tr -d '.')
        if [ "''${_niri_num:-0}" -ge 2612 ] 2>/dev/null; then
          niri_hold_ready="$_niri_ver"
        fi
      fi

      # --- Build the attention block ---
      alert_lines=()
      hint_lines=()

      for u in "''${failed_system[@]}"; do
        alert_lines+=("''${RED}✗ $u — failed''${NC}")
      done
      for u in "''${failed_user[@]}"; do
        alert_lines+=("''${RED}✗ $u — failed (user)''${NC}")
      done
      # "crash-looping (N restarts)", or just "failing, will restart" on the first failure
      loop_label() {
        local n
        n=$(systemctl "$@" -p NRestarts --value 2>/dev/null)
        if [ "''${n:-0}" -gt 0 ] 2>/dev/null; then echo "crash-looping ($n restarts)"; else echo "failing, will restart"; fi
      }
      for u in "''${looping_system[@]}"; do
        alert_lines+=("''${RED}✗ $u — $(loop_label show "$u")''${NC}")
      done
      for u in "''${looping_user[@]}"; do
        alert_lines+=("''${RED}✗ $u — $(loop_label --user show "$u") (user)''${NC}")
      done
      if [ "$failed_total" -eq 1 ]; then
        # Single failure: print copy-pasteable commands
        if [ "''${#problem_user[@]}" -eq 1 ]; then
          hint_lines+=("logs:   journalctl --user -eu ''${problem_user[0]}")
          hint_lines+=("status: systemctl --user status ''${problem_user[0]}")
        else
          hint_lines+=("logs:   journalctl -eu ''${problem_system[0]}")
          hint_lines+=("status: systemctl status ''${problem_system[0]}")
        fi
      elif [ "$failed_total" -gt 1 ]; then
        hint_lines+=("logs:   journalctl -eu <unit>   (add --user for user units)")
        hint_lines+=("status: systemctl status <unit>")
      fi

      # Daily backup >36h old (only when we have a timestamp - after a fresh
      # boot the timer hasn't fired yet and "never" would be a false alarm)
      if [ "$backup_epoch" -gt 0 ] && [ $(( (now - backup_epoch) / 3600 )) -gt 36 ]; then
        alert_lines+=("''${YELLOW}! backup overdue — last run $backup_status''${NC}")
        hint_lines+=("check:  journalctl -eu restic-backups-fullMachine.service")
      fi

      # Timeline snapshots >26h old
      if [ "$snap_epoch" -gt 0 ] && [ $(( (now - snap_epoch) / 3600 )) -gt 26 ]; then
        alert_lines+=("''${YELLOW}! snapshots overdue — last run $snapshot_status''${NC}")
        hint_lines+=("check:  journalctl -eu snapper-timeline.service")
      fi

      # Last auto-upgrade failed (skip if already listed as a failed unit)
      if [ "$upgrade_epoch" -gt 0 ] && [ -n "$upgrade_result" ] && [ "$upgrade_result" != "success" ]; then
        case " ''${failed_system[*]} " in
          *" nixos-upgrade.service "*) : ;;
          *)
            alert_lines+=("''${RED}! last auto-upgrade failed ($upgrade_result) — ran $upgrade_status''${NC}")
            hint_lines+=("logs:   journalctl -eu nixos-upgrade.service")
            ;;
        esac
      fi

      if [ "$reboot_needed" = true ]; then
        alert_lines+=("''${YELLOW}! reboot required — kernel updated since boot''${NC}")
        hint_lines+=("fix:    sudo reboot")
      fi

      if [ "$updates_available" != "unknown" ]; then
        alert_lines+=("''${YELLOW}! flake inputs stale — $updates_available''${NC}")
        hint_lines+=("fix:    cd ${flakeDir} && nix flake update")
      fi

      if [ -n "$stable_behind" ]; then
        alert_lines+=("''${YELLOW}! nixpkgs-stable behind — $stable_behind (pinned release likely EOL)''${NC}")
        hint_lines+=("fix:    set nixpkgs-stable.url to nixos-''${stable_behind##* } in ${flakeDir}/flake.nix")
      fi

      if [ -n "$niri_hold_ready" ]; then
        alert_lines+=("''${YELLOW}! niri $niri_hold_ready supports hold-to-talk — Hex's Mod+D still toggles''${NC}")
        hint_lines+=("fix:    use the press/release bind in the comment above Mod+D in ${flakeDir}/desktops/niri/config.kdl")
      fi

      # Filesystems at >=90% capacity (deduped by device: / and /home are
      # subvolumes of the same btrfs disk). Skips unmounted / automount
      # targets so we don't trigger a mount just to check.
      declare -A _seen_dev
      for mnt in / /home /games /mnt/data; do
        fstype=$(findmnt -rn -o FSTYPE "$mnt" 2>/dev/null | tail -n1)
        if [ -z "$fstype" ] || [ "$fstype" = "autofs" ]; then continue; fi
        read -r dev pcent < <(df --output=source,pcent "$mnt" 2>/dev/null | tail -n1)
        if [ -z "$dev" ] || [ -n "''${_seen_dev[$dev]}" ]; then continue; fi
        _seen_dev[$dev]=1
        pct=''${pcent%\%}
        if [ "$pct" -ge 90 ] 2>/dev/null; then
          alert_lines+=("''${YELLOW}! $mnt at ''${pct}% capacity''${NC}")
        fi
      done

      print_alert_block() {
        local n=''${#alert_lines[@]} line
        [ "$n" -eq 0 ] && return
        echo ""
        if [ "$n" -eq 1 ]; then
          echo -e "  ''${BOLD}''${RED}⚠ 1 issue needs attention''${NC}"
        else
          echo -e "  ''${BOLD}''${RED}⚠ $n issues need attention''${NC}"
        fi
        for line in "''${alert_lines[@]}"; do
          echo -e "    $line"
        done
        for line in "''${hint_lines[@]}"; do
          echo -e "    ''${YELLOW}→ $line''${NC}"
        done
        echo ""
      }

      if [ "$SHOW_DETAILED" = true ]; then
        # DETAILED VIEW (first of day or --force)
        nixos_version=$(nixos-version | cut -d' ' -f1)
        generation=$(readlink /nix/var/nix/profiles/system | grep -oP 'system-\K[0-9]+' || echo "?")
        kernel=$(uname -r)

        uptime_seconds=$(cut -d' ' -f1 /proc/uptime | cut -d'.' -f1)
        uptime_days=$((uptime_seconds / 86400))
        uptime_hours=$(( (uptime_seconds % 86400) / 3600 ))
        if [ "$uptime_days" -gt 0 ]; then
          uptime_info="''${uptime_days}d ''${uptime_hours}h"
        else
          uptime_info="''${uptime_hours}h"
        fi

        load_avg=$(awk '{print $1}' /proc/loadavg)
        mem_total=$(free -h | awk '/^Mem:/ {print $2}')
        mem_used=$(free -h | awk '/^Mem:/ {print $3}')
        mem_percent=$(free | awk '/^Mem:/ {printf "%.0f", $3/$2 * 100}')
        disk_info=$(df -h / | awk 'NR==2 {print $3"/"$2" ("$5")"}')

        echo ""
        echo "Welcome to NixOS $nixos_version ($(uname -m))"

        if [ "''${#alert_lines[@]}" -gt 0 ]; then
          print_alert_block
        else
          echo ""
          echo -e "  ''${GREEN}✓ all services running''${NC}"
          echo ""
        fi

        echo "  System information as of $(date '+%a %b %d %H:%M:%S %Y')"
        echo ""
        echo "  System load:    $load_avg"
        echo "  Usage of /:     $disk_info"
        echo "  Memory usage:   $mem_used/$mem_total ($mem_percent%)"
        echo "  Processes:      $(ps -e --no-headers | wc -l)"
        echo "  Uptime:         $uptime_info"
        echo "  Kernel:         $kernel"
        echo "  NixOS version:  $nixos_version"
        echo "  Generation:     $generation"
        echo ""
        echo "  Last backup:    $backup_status"
        echo "  Last snapshot:  $snapshot_status"
        echo "  Last upgrade:   $upgrade_status"
        echo ""
      else
        # MINIMAL VIEW (rest of day) - full alert block, silent when healthy
        print_alert_block
      fi
    '')
  ];

  # Run it on every new interactive terminal (home-manager)
  home-manager.users.michael = {
    programs.bash.initExtra = ''
      nixos-health
    '';
    programs.fish.interactiveShellInit = ''
      nixos-health
    '';
  };
}
