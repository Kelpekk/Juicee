## In-editor addon updater - fetches the latest GitHub release, compares against
## the version in plugin.cfg, and (on confirmation) downloads + extracts the new
## archive over addons/juicee/.
##
## Wired into the JuiceeGraph toolbar's "Update" button. Godot has no
## built-in addon updating, so this fills the gap for end-users.
##
## Edit GITHUB_REPO below to match wherever the addon is hosted.
@tool
class_name JuiceeUpdater
extends Node

## "<owner>/<repo>" on GitHub. Change this if you fork.
const GITHUB_REPO := "Kelpekk/Juicee"

const RELEASES_API := "https://api.github.com/repos/%s/releases/latest"
const PLUGIN_CFG_PATH := "res://addons/juicee/plugin.cfg"
const ADDON_DIR := "res://addons/juicee/"

signal check_completed(latest_version: String, current_version: String, release_data: Dictionary)
signal check_failed(message: String)
signal install_completed
signal install_failed(message: String)

var _http: HTTPRequest
var _busy := false

func _ready() -> void:
	_http = HTTPRequest.new()
	add_child(_http)

## Reads the current version from plugin.cfg (returns "0.0.0" if unreadable).
static func get_current_version() -> String:
	var cfg := ConfigFile.new()
	if cfg.load(PLUGIN_CFG_PATH) != OK:
		return "0.0.0"
	return str(cfg.get_value("plugin", "version", "0.0.0"))

## Compares "X.Y.Z" strings. Returns 1 if a > b, -1 if a < b, 0 if equal.
## Non-numeric / missing components default to 0.
static func compare_versions(a: String, b: String) -> int:
	var pa := a.split(".")
	var pb := b.split(".")
	var n := maxi(pa.size(), pb.size())
	for i in n:
		var ai := int(pa[i]) if i < pa.size() else 0
		var bi := int(pb[i]) if i < pb.size() else 0
		if ai > bi: return 1
		if ai < bi: return -1
	return 0

## Hits the GitHub releases API. Emits check_completed or check_failed.
func check_for_updates() -> void:
	if _busy:
		check_failed.emit("Update operation already in progress")
		return
	_busy = true
	_http.request_completed.connect(_on_check_response, CONNECT_ONE_SHOT)
	var url := RELEASES_API % GITHUB_REPO
	var headers := PackedStringArray([
		"User-Agent: godot-juicee-updater",
		"Accept: application/vnd.github+json",
	])
	var err := _http.request(url, headers)
	if err != OK:
		_busy = false
		check_failed.emit("HTTPRequest error: %d" % err)

func _on_check_response(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	_busy = false
	if result != HTTPRequest.RESULT_SUCCESS:
		check_failed.emit("Network error (offline?)")
		return
	if code == 404:
		check_failed.emit("Repository %s has no releases yet" % GITHUB_REPO)
		return
	if code != 200:
		check_failed.emit("GitHub returned HTTP %d" % code)
		return
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if typeof(parsed) != TYPE_DICTIONARY:
		check_failed.emit("Could not parse GitHub response")
		return
	var data: Dictionary = parsed
	var tag: String = str(data.get("tag_name", ""))
	if tag.is_empty():
		check_failed.emit("Release missing tag_name")
		return
	var latest := tag.lstrip("v")
	check_completed.emit(latest, get_current_version(), data)

## Downloads the release archive and extracts it over addons/juicee/.
## Prefers a user-attached .zip release asset; falls back to GitHub's
## auto-generated source archive.
func download_and_install(release_data: Dictionary) -> void:
	if _busy:
		install_failed.emit("Update operation already in progress")
		return
	_busy = true

	var assets: Array = release_data.get("assets", [])
	var zip_url := ""
	for asset in assets:
		var asset_name: String = str(asset.get("name", ""))
		if asset_name.ends_with(".zip"):
			zip_url = str(asset.get("browser_download_url", ""))
			break
	if zip_url.is_empty():
		zip_url = str(release_data.get("zipball_url", ""))
	if zip_url.is_empty():
		_busy = false
		install_failed.emit("Release has no downloadable archive")
		return

	_http.request_completed.connect(_on_download_response, CONNECT_ONE_SHOT)
	var headers := PackedStringArray(["User-Agent: godot-juicee-updater"])
	var err := _http.request(zip_url, headers)
	if err != OK:
		_busy = false
		install_failed.emit("Download request error: %d" % err)

func _on_download_response(result: int, code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	_busy = false
	if result != HTTPRequest.RESULT_SUCCESS or code >= 400:
		install_failed.emit("Download failed (HTTP %d)" % code)
		return

	# Write the archive to user:// then extract via ZIPReader.
	var tmp_path := "user://_juicee_update.zip"
	var out := FileAccess.open(tmp_path, FileAccess.WRITE)
	if not out:
		install_failed.emit("Could not write temp archive")
		return
	out.store_buffer(body)
	out.close()

	var archive := ProjectSettings.globalize_path(tmp_path)
	var too_old := _godot_too_old(archive)
	if not too_old.is_empty():
		DirAccess.remove_absolute(archive)
		install_failed.emit(too_old)
		return
	# No install without a way back.
	var backup := backup_current()
	if backup.is_empty():
		DirAccess.remove_absolute(archive)
		install_failed.emit("Could not back up %s first, so nothing was changed" % ADDON_DIR)
		return
	var written: PackedStringArray = []
	var ok := _extract_archive(archive, written)
	DirAccess.remove_absolute(archive)
	_save_written(backup, written)
	if ok:
		install_completed.emit()
	else:
		install_failed.emit("Could not extract archive into %s. The copy from before is in %s" % [ADDON_DIR, backup])

#region Backup and roll back

## Copies of addons/juicee from before each update, outside the project so they are not imported.
const BACKUP_DIR := "user://juicee_backups/"
const BACKUPS_KEPT := 3

## Zips every file of addons/juicee, the user's own files in it included, into BACKUP_DIR.
## Returns the zip's path, or "" when it could not be written.
static func backup_current() -> String:
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path(BACKUP_DIR))
	var path := BACKUP_DIR + "juicee-%s-%d.zip" % [get_current_version(), int(Time.get_unix_time_from_system())]
	var zip := ZIPPacker.new()
	if zip.open(ProjectSettings.globalize_path(path)) != OK:
		return ""
	for rel in _files_under(ADDON_DIR, ""):
		var data := FileAccess.get_file_as_bytes(ADDON_DIR + rel)
		if zip.start_file("addons/juicee/" + rel) != OK:
			zip.close()
			return ""
		zip.write_file(data)
		zip.close_file()
	zip.close()
	_drop_old_backups()
	return path

## The newest backup as {path, version}, or {} when there is none.
static func latest_backup() -> Dictionary:
	var dir := DirAccess.open(BACKUP_DIR)
	if not dir:
		return {}
	var zips: Array = []
	for f in dir.get_files():
		if f.ends_with(".zip"):
			zips.append(f)
	if zips.is_empty():
		return {}
	zips.sort_custom(func(a: String, b: String) -> bool: return _stamp(a) > _stamp(b))
	var name: String = zips[0]
	return {"path": BACKUP_DIR + name, "version": name.trim_prefix("juicee-").get_slice("-", 0)}

## Puts the addon back as `backup_path` holds it. Files the update after it added are removed
## first, since a newer file left beside older ones may not compile; files the update did not
## write, the user's own, are left alone.
static func restore_backup(backup_path: String) -> bool:
	var zip := ZIPReader.new()
	if zip.open(ProjectSettings.globalize_path(backup_path)) != OK:
		return false
	var held := {}
	for f in zip.get_files():
		held[f.trim_prefix("addons/juicee/")] = true
	zip.close()
	var log_path := backup_path.get_basename() + ".json"
	var written: Variant = JSON.parse_string(FileAccess.get_file_as_string(log_path)) if FileAccess.file_exists(log_path) else []
	if written is Array:
		for rel in written:
			if not held.has(rel) and _safe_relative(str(rel)):
				DirAccess.remove_absolute(ProjectSettings.globalize_path(ADDON_DIR + str(rel)))
	return _extract_archive(ProjectSettings.globalize_path(backup_path), PackedStringArray())

## Deletes a backup and its list, once it has been put back.
static func forget_backup(backup_path: String) -> void:
	DirAccess.remove_absolute(ProjectSettings.globalize_path(backup_path))
	DirAccess.remove_absolute(ProjectSettings.globalize_path(backup_path.get_basename() + ".json"))

static func _save_written(backup_path: String, written: PackedStringArray) -> void:
	var f := FileAccess.open(backup_path.get_basename() + ".json", FileAccess.WRITE)
	if f:
		f.store_string(JSON.stringify(Array(written)))
		f.close()

static func _files_under(root: String, rel: String) -> PackedStringArray:
	var out: PackedStringArray = []
	var dir := DirAccess.open(root + rel)
	if not dir:
		return out
	for f in dir.get_files():
		out.append(rel + f)
	for d in dir.get_directories():
		out.append_array(_files_under(root, rel + d + "/"))
	return out

static func _stamp(file: String) -> int:
	return int(file.get_basename().get_slice("-", file.get_basename().get_slice_count("-") - 1))

static func _drop_old_backups() -> void:
	var dir := DirAccess.open(BACKUP_DIR)
	if not dir:
		return
	var zips: Array = []
	for f in dir.get_files():
		if f.ends_with(".zip"):
			zips.append(f)
	zips.sort_custom(func(a: String, b: String) -> bool: return _stamp(a) > _stamp(b))
	for i in range(BACKUPS_KEPT, zips.size()):
		dir.remove(zips[i])
		dir.remove(str(zips[i]).get_basename() + ".json")

## Why the archive cannot be installed on this Godot, from the godot_min its plugin.cfg names, or
## "". Releases before 2.0.2 name none.
func _godot_too_old(absolute_zip_path: String) -> String:
	var zip := ZIPReader.new()
	if zip.open(absolute_zip_path) != OK:
		return ""
	var cfg_text := ""
	for f in zip.get_files():
		if f.ends_with("addons/juicee/plugin.cfg"):
			cfg_text = zip.read_file(f).get_string_from_utf8()
			break
	zip.close()
	var cfg := ConfigFile.new()
	if cfg_text.is_empty() or cfg.parse(cfg_text) != OK:
		return ""
	var need := str(cfg.get_value("plugin", "godot_min", ""))
	var info := Engine.get_version_info()
	var have := "%d.%d.%d" % [info.major, info.minor, info.patch]
	if not need.is_empty() and compare_versions(have, need) < 0:
		return "This version needs Godot %s or newer, and this editor is %s. Nothing was changed." % [need, have]
	return ""

#endregion

## Reads the archive and copies every entry under "<prefix>/addons/juicee/..."
## to "res://addons/juicee/...", overwriting existing files. `written` collects the paths it wrote.
static func _extract_archive(absolute_zip_path: String, written: PackedStringArray) -> bool:
	var zip := ZIPReader.new()
	if zip.open(absolute_zip_path) != OK:
		return false

	var files := zip.get_files()
	# GitHub source archives nest everything under "<repo>-<sha>/". Find that
	# prefix by looking for the first entry containing "addons/juicee/".
	var marker := "addons/juicee/"
	var prefix := ""
	for f in files:
		var idx := f.find(marker)
		if idx >= 0:
			prefix = f.substr(0, idx)
			break
	if prefix.is_empty() and not _has_any_addon_entry(files):
		zip.close()
		return false

	for f in files:
		var rel := ""
		if f.begins_with(prefix + marker):
			rel = f.substr((prefix + marker).length())
		elif prefix.is_empty() and f.begins_with(marker):
			rel = f.substr(marker.length())
		else:
			continue
		if rel.is_empty() or rel.ends_with("/"):
			continue  # skip directory entries
		# Nothing in an archive gets to write outside the addon's folder: an entry with ".." in it,
		# a backslash, a drive or an absolute path is skipped.
		if not _safe_relative(rel):
			continue
		var target := ADDON_DIR + rel
		DirAccess.make_dir_recursive_absolute(target.get_base_dir())
		var content := zip.read_file(f)
		var w := FileAccess.open(target, FileAccess.WRITE)
		if not w:
			zip.close()
			return false
		w.store_buffer(content)
		w.close()
		written.append(rel)

	zip.close()
	return true

## Whether `rel`, a path from an archive, stays inside the folder it is joined to.
static func _safe_relative(rel: String) -> bool:
	if rel.begins_with("/") or rel.contains(":") or rel.contains(char(92)):
		return false
	for part in rel.split("/"):
		if part == "..":
			return false
	return true

static func _has_any_addon_entry(files: PackedStringArray) -> bool:
	for f in files:
		if f.find("addons/juicee/") >= 0:
			return true
	return false
