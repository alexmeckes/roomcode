@tool
extends EditorPlugin
## Enabling the plugin adds the `Roomcode` autoload (disabling removes it) and lists the roomcode/*
## settings, with their defaults, in Project Settings (Advanced Settings on).

const AUTOLOAD := "Roomcode"

func _enable_plugin() -> void:
	if not ProjectSettings.has_setting("autoload/" + AUTOLOAD):
		add_autoload_singleton(AUTOLOAD, "res://addons/roomcode/net.gd")

func _disable_plugin() -> void:
	remove_autoload_singleton(AUTOLOAD)

func _enter_tree() -> void:
	_setting("signal_url", NetSchema.DEFAULT_SIGNAL_URL)
	_setting("app_key", "")
	_setting("tick_rate", 30)
	_setting("tick_mode", "free", PROPERTY_HINT_ENUM, "free,after_physics")
	_setting("interpolation", "adaptive", PROPERTY_HINT_ENUM, "adaptive,fixed")
	_setting("interpolation_delay_ticks", 3)
	_setting("world_bound", 300.0)
	_setting("snapshot_byte_cap", 1200)

## A setting left at its default is not written to project.godot; NetSchema falls back to the same value.
func _setting(key: String, default: Variant, hint: PropertyHint = PROPERTY_HINT_NONE, hint_string: String = "") -> void:
	var path := "roomcode/" + key
	if not ProjectSettings.has_setting(path):
		ProjectSettings.set_setting(path, default)
	ProjectSettings.set_initial_value(path, default)
	ProjectSettings.add_property_info({"name": path, "type": typeof(default), "hint": hint, "hint_string": hint_string})
