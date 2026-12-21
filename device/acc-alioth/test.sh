#!/bin/sh
# Only the temporary power_supply tree is visible to the test scripts.
set -eu
cd "$(dirname "$0")"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
charger=$root/pm8150b-charger
battery=$root/qcom-battery
node=$charger/charge_behaviour
adc=$charger/test:adc@3100/iio:device7
mkdir -p "$charger/device" "$battery" "$adc"
for script in acc accd; do
  sed -e "s|/sys/class/power_supply|$root|g" \
      -e "s|/etc/acc.conf|$root/acc.conf|g" "$script" > "$root/$script"
done

# Each row specifies the expected write (- means none), next capacity,
# and an optional mode reset. Emulate the kernel's bracketed readback.
cat > "$root/acc.conf" <<'EOF'
logger() { echo "$*" >> "$root/log"; }
mode() {
  case "$1" in
    auto) echo '[auto] inhibit-charge force-discharge' ;;
    inhibit-charge) echo 'auto [inhibit-charge] force-discharge' ;;
    force-discharge) echo 'auto inhibit-charge [force-discharge]' ;;
    *) exit 1 ;;
  esac > "$BEHAVIOUR"
}
snapshot() { cat "$BEHAVIOUR" 2>/dev/null || echo missing; }
previous=$(snapshot)
sleep() {
  read -r expected next reset || exit 1
  actual=$(snapshot)
  wanted=$expected
  [ "$expected" != - ] || wanted=$previous
  [ "$actual" = "$wanted" ] || {
    echo "at $cap% expected '$wanted', got '$actual'" >&2
    exit 1
  }
  if [ "$expected" != - ]; then mode "$expected"; fi
  if [ -n "$reset" ]; then mode "$reset"; fi
  [ "$next" != stop ] || exit 0
  echo "$next" > "$CAPACITY"
  previous=$(snapshot)
}
EOF
export root
echo 1 > "$charger/online"
echo 'Not charging' > "$charger/status"
echo USB > "$charger/type"
echo 50 > "$battery/capacity"
echo 3900000 > "$battery/voltage_now"
echo -3000 > "$battery/current_now"
echo 30000 > "$adc/in_voltage_usbin_i_input"
echo 9000000 > "$adc/in_voltage_usbin_v_input"

# Missing and malformed modes cannot trigger a fallback or create a node.
echo '- stop' | sh "$root/accd" 2>"$root/missing-error"
test ! -e "$node"
grep -q 'retrying' "$root/log"
sh "$root/acc" -i | grep -qx 'charge_behaviour unknown'
echo 'auto inhibit-charge force-discharge' > "$node"
echo '- stop' | sh "$root/accd"
sh "$root/acc" -i | grep -qx 'charge_behaviour unknown'
grep -qx 'Not charging' "$charger/status"

# Hold above the lower threshold and reapply after a charger reset.
echo '[auto] inhibit-charge force-discharge' > "$node"
sh "$root/acc" -i | grep -qx 'charging_enabled 1'
sh "$root/accd" <<'EOF'
inhibit-charge 49
- 48 auto
inhibit-charge 21
- 20
auto 49
- 50
inhibit-charge stop
EOF
test "$(cat "$node")" = auto

# A pre-existing hold survives exit. USB input is measured even when idle.
echo 'auto [inhibit-charge] force-discharge' > "$node"
echo '- stop' | sh "$root/accd"
sh "$root/acc" -i > "$root/info"
grep -qx 'charge_behaviour inhibit-charge' "$root/info"
grep -qx 'charging_enabled 0' "$root/info"
grep -qx 'power_supply_amps 0.15A' "$root/info"
grep -qx 'power_supply_volts 9.00V' "$root/info"
grep -qx 'power_supply_watts 1.35W' "$root/info"
rm "$adc/in_voltage_usbin_i_input"
sh "$root/acc" -i | grep -qx 'power_supply n/a'

# A gauge failure releases our hold. A mode changed by someone else survives.
echo '[auto] inhibit-charge force-discharge' > "$node"
sh "$root/accd" <<'EOF'
inhibit-charge invalid
auto stop
EOF
echo 99 > "$battery/capacity"
echo 'inhibit-charge stop force-discharge' | sh "$root/accd"
echo 0 > "$charger/online"
sh "$root/acc" -i | grep -qx 'charge_behaviour force-discharge'

echo 'resume_capacity=40' >> "$root/acc.conf"
echo 'suspend_behaviour=force-discharge' >> "$root/acc.conf"
echo '[auto] inhibit-charge force-discharge' > "$node"
sh "$root/accd" <<'EOF'
force-discharge 41
- 40
auto stop
EOF
echo 'suspend_behaviour=invalid' >> "$root/acc.conf"
if sh "$root/accd" </dev/null 2>"$root/config-error"; then exit 1; fi
grep -q 'invalid suspend_behaviour' "$root/config-error"
echo "acc-alioth tests passed"
