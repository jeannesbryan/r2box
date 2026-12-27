module main

import os

fn test_compact_size_text_uses_adaptive_units() {
	assert compact_size_text(0) == '0 B'
	assert compact_size_text(512) == '512 B'
	assert compact_size_text(1024) == '1.0 KiB'
	assert compact_size_text(5 * 1024 * 1024) == '5.0 MiB'
}

fn test_expand_xdg_dir_value_accepts_home_forms() {
	home := '/home/example'
	dollar := '$'
	assert expand_xdg_dir_value(dollar + 'HOME/Downloads', home) == '/home/example/Downloads'
	assert expand_xdg_dir_value(dollar + '{HOME}/Downloads', home) == '/home/example/Downloads'
	assert expand_xdg_dir_value('/var/tmp', home) == '/var/tmp'
}

fn test_endpoint_placeholder_and_http_policy() {
	assert endpoint_is_placeholder('https://<ACCOUNT_ID>.r2.cloudflarestorage.com')
	assert !endpoint_is_placeholder('https://abc.r2.cloudflarestorage.com')
	assert endpoint_http_allowed('https://example.r2.cloudflarestorage.com')
	assert endpoint_http_allowed('http://127.0.0.1:9000')
	assert endpoint_http_allowed('http://localhost:9000')
	assert !endpoint_http_allowed('http://minio.example:9000')
}

fn test_range_body_matches_requested_window() {
	assert expected_range_len(0, 4) == 5
	assert range_body_matches(5, 0, 4)
	assert !range_body_matches(4, 0, 4)
	assert !range_body_matches(6, 0, 4)
}

fn test_connection_fingerprint_trims_fields() {
	a := connection_fingerprint(' https://e ', ' key ', ' secret ', ' bucket ')
	b := connection_fingerprint('https://e', 'key', 'secret', 'bucket')
	assert a == b
}

fn test_download_folder_from_requested_keeps_custom_directory() {
	tmp := os.join_path(os.temp_dir(), 'r2box-download-folder-test')
	os.mkdir_all(tmp) or { panic(err) }
	defer {
		os.rmdir(tmp) or {}
	}
	assert download_folder_from_requested(tmp) == tmp
	file_path := os.join_path(tmp, 'photo.jpg')
	assert download_folder_from_requested(file_path) == tmp
	assert default_download_path_in(tmp, 'album/photo.jpg') == os.join_path(tmp, 'photo.jpg')
}

fn test_progress_percent_bounds() {
	assert progress_percent(0, 0) == 0
	assert progress_percent(50, 100) == 50
	assert progress_percent(200, 100) == 100
}

fn test_unique_file_paths_drops_blanks_and_duplicates() {
	got := unique_file_paths([' /tmp/a ', '', '/tmp/a', '/tmp/b'])
	assert got == ['/tmp/a', '/tmp/b']
}
