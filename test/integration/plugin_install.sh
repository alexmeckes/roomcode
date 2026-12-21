#!/bin/sh
# A blank project with only addons/roomcode copied in: enabling the plugin must be the whole install
# (the Roomcode autoload, the settings, the hosted Worker as the default), and disabling it cleans up.
cd "$(dirname "$0")/../.."
GODOT="${GODOT:-godot}"
D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT INT TERM
mkdir -p "$D/addons/toggle" && cp -R addons/roomcode "$D/addons/roomcode"
cat >"$D/addons/toggle/plugin.cfg" <<EOF
[plugin]
name="toggle"
description="Stands in for the person at Project Settings > Plugins."
author="test"
version="1"
script="toggle.gd"
EOF
cat >"$D/addons/toggle/toggle.gd" <<'EOF'
@tool
extends EditorPlugin
func _enter_tree() -> void:
	_run.call_deferred()
func _run() -> void:
	var on := not FileAccess.file_exists("res://was_on")
	EditorInterface.set_plugin_enabled("roomcode", on)
	if on:
		FileAccess.open("res://was_on", FileAccess.WRITE).store_string("1")
	print("listed=%s" % ProjectSettings.has_setting("roomcode/signal_url"))
	ProjectSettings.save()
EOF
cat >"$D/check.gd" <<'EOF'
extends SceneTree
func _process(_d: float) -> bool:
	var s := root.get_node_or_null("Roomcode")
	print("autoload=%s worker=%s" % [s is NetSession, NetSchema.signal_url()])
	return true
EOF
printf 'config_version=5\n[application]\nconfig/name="blank"\nconfig/features=PackedStringArray("4.7")\n[editor_plugins]\nenabled=PackedStringArray("res://addons/toggle/plugin.cfg")\n' >"$D/project.godot"
run() { perl -e 'alarm shift; exec @ARGV' 60 "$GODOT" --headless --path "$D" "$@" 2>&1; }
run --import >/dev/null; rm -f "$D/was_on"
sed -i.bak '/^Roomcode=/d; /addons\/roomcode\/plugin.cfg/s/"res:\/\/addons\/roomcode\/plugin.cfg"\(, \)*//' "$D/project.godot"
run --editor --quit | grep -E "listed=|SCRIPT ERROR"
ON="$(run -s check.gd | grep -E 'autoload=|SCRIPT ERROR')"
echo "enabled:  $ON"
run --editor --quit >/dev/null
OFF="$(grep -c '^Roomcode=' "$D/project.godot")"
echo "disabled: $OFF autoload lines left"
[ "$ON" = "autoload=true worker=wss://signal.roomcode.dev" ] && [ "$OFF" = 0 ] && echo PASS || { echo FAIL; cat "$D/project.godot"; exit 1; }
