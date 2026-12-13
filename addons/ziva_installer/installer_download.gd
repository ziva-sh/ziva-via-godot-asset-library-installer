@tool
extends Node

signal state_changed(state: String, progress: float)
signal error_occurred(message: String)

const MAX_API_RETRIES := 3

var _http_api: HTTPRequest
var _http_download: HTTPRequest
var _download_tag: String = ""
var _download_path: String = ""
var _api_retries := 0


func _ready() -> void:
	_http_api = HTTPRequest.new()
	_http_api.request_completed.connect(_on_api_request_completed)
	add_child(_http_api)

	_http_download = HTTPRequest.new()
	_http_download.request_completed.connect(_on_download_completed)
	add_child(_http_download)


func get_retry_count() -> int:
	return _api_retries


func _api_url() -> String:
	if OS.has_environment("ZIVA_INSTALLER_API_URL"):
		var override := OS.get_environment("ZIVA_INSTALLER_API_URL")
		print("ZivaInstaller: Using API URL override: " + override)
		return override
	return "https://api.github.com/repos/ziva-sh/ziva-agent-plugin-godot/releases/latest"


func start_install() -> void:
	_api_retries = 0
	state_changed.emit("downloading", 0.0)
	_request_api()


func _request_api() -> void:
	var err := _http_api.request(
		_api_url(),
		["Accept: application/vnd.github+json", "User-Agent: ZivaInstaller"]
	)
	if err != OK:
		error_occurred.emit("Failed to start API request: " + str(err))


func _process(_delta: float) -> void:
	if _http_download.get_http_client_status() == HTTPClient.STATUS_BODY:
		var body_size := _http_download.get_body_size()
		var downloaded := _http_download.get_downloaded_bytes()
		if body_size > 0:
			var progress := float(downloaded) / float(body_size)
			state_changed.emit("downloading", progress)


func _on_api_request_completed(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray) -> void:
	if result != HTTPRequest.RESULT_SUCCESS or response_code != 200:
		var transient := result != HTTPRequest.RESULT_SUCCESS or response_code >= 500 or response_code == 429 or response_code == 0
		if transient and _api_retries < MAX_API_RETRIES:
			_api_retries += 1
			state_changed.emit("retrying", 0.0)
			await get_tree().create_timer(pow(2, _api_retries - 1)).timeout
			if not is_inside_tree():
				return
			_request_api()
			return
		if response_code >= 500:
			error_occurred.emit("GitHub is temporarily unavailable (HTTP %d). Please click Retry in a moment." % response_code)
			return
		error_occurred.emit("GitHub API request failed (code: %d, result: %d)" % [response_code, result])
		return

	var json := JSON.new()
	var parse_err := json.parse(body.get_string_from_utf8())
	if parse_err != OK:
		error_occurred.emit("Failed to parse GitHub API response")
		return

	var data: Dictionary = json.data
	if not data.has("tag_name"):
		error_occurred.emit("No tag_name in GitHub release response")
		return

	_download_tag = data["tag_name"]
	var suffix := _get_platform_suffix()
	if suffix == "":
		error_occurred.emit("Unsupported platform: " + OS.get_name() + "-" + Engine.get_architecture_name())
		return

	var url := "https://github.com/ziva-sh/ziva-agent-plugin-godot/releases/download/%s/ziva-ai-agent-%s-godot-v4.2.0-%s.zip" % [_download_tag, _download_tag, suffix]
	_download_path = OS.get_user_data_dir() + "/ziva_installer_temp.zip"

	_http_download.download_file = _download_path
	var err := _http_download.request(url, ["User-Agent: ZivaInstaller"])
	if err != OK:
		error_occurred.emit("Failed to start download: " + str(err))


func _on_download_completed(result: int, response_code: int, _headers: PackedStringArray, _body: PackedByteArray) -> void:
	if result != HTTPRequest.RESULT_SUCCESS or response_code != 200:
		error_occurred.emit("Download failed (code: %d, result: %d)" % [response_code, result])
		return

	state_changed.emit("extracting", 1.0)
	_extract_zip()


func _extract_zip() -> void:
	var reader := ZIPReader.new()
	var err := reader.open(_download_path)
	if err != OK:
		error_occurred.emit("Failed to open ZIP file: " + str(err))
		return

	var files := reader.get_files()
	for file_path in files:
		# Zip already contains paths like "addons/ziva_agent/..."
		if not file_path.begins_with("addons/ziva_agent/"):
			continue

		if file_path.ends_with("/"):
			DirAccess.make_dir_recursive_absolute("res://" + file_path)
			continue

		var data := reader.read_file(file_path)
		var dest := "res://" + file_path
		var dir_path := dest.get_base_dir()
		DirAccess.make_dir_recursive_absolute(dir_path)

		var f := FileAccess.open(dest, FileAccess.WRITE)
		if f == null:
			push_warning("ZivaInstaller: Could not write: " + dest)
			continue
		f.store_buffer(data)
		f.close()

	reader.close()

	# Clean up temp file
	DirAccess.remove_absolute(_download_path)

	# Godot's FileAccess creates files with 644 permissions, but CEF
	# sub-processes (ziva_cef_helper, chrome-sandbox) need execute bits.
	_fix_executable_permissions()

	state_changed.emit("complete", 1.0)


func _fix_executable_permissions() -> void:
	var os_name := OS.get_name()
	if os_name != "Linux" and os_name != "macOS":
		return

	var bin_path := ProjectSettings.globalize_path("res://addons/ziva_agent/bin")
	var exit_code := OS.execute("chmod", ["-R", "+x", bin_path])
	if exit_code != 0:
		push_error("ZivaInstaller: chmod failed (exit %d) on %s" % [exit_code, bin_path])


func _get_platform_suffix() -> String:
	var os_name := OS.get_name()
	match os_name:
		"Windows":
			if OS.has_feature("arm64"):
				return "windows-arm64"
			return "windows-x64"
		"macOS":
			return "macos-universal"
		"Linux":
			if OS.has_feature("arm64"):
				return "linux-arm64"
			return "linux-x64"
		"Android":
			if OS.has_feature("arm64"):
				return "android-arm64"
			if OS.has_feature("x86_64"):
				return "android-x64"
	return ""
