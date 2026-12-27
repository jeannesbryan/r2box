module main

import net.s3
import os
import ui

const app_version = '0.8.1'
const download_chunk_size = i64(5 * 1024 * 1024)
const upload_chunk_size = i64(5 * 1024 * 1024)
// copy_chunk_size bounds the memory a copy/move holds at once. It must stay at
// or above the S3 multipart minimum part size (5 MiB) because every chunk
// except the last is uploaded as one part.
const copy_chunk_size = i64(5 * 1024 * 1024)
const picker_page_size = 18
const picker_spacer_id = '__r2box_picker_spacer__'

struct ObjectDetailsJob {
	endpoint   string
	access_key string
	secret_key string
	bucket     string
	key        string
	cancel     chan bool
}

struct ObjectDetailsEvent {
	key           string
	size          i64
	last_modified string
	etag          string
	content_type  string
	error_message string
	cancelled     bool
}

enum UploadEventKind {
	progress
	completed
	failed
	cancelled
}

struct UploadJob {
	endpoint   string
	access_key string
	secret_key string
	bucket     string
	key        string
	local_path string
	total      i64
}

struct UploadEvent {
	kind     UploadEventKind
	key      string
	uploaded i64
	total    i64
	message  string
}

enum DownloadEventKind {
	progress
	completed
	failed
	cancelled
}

struct DownloadJob {
	endpoint     string
	access_key   string
	secret_key   string
	bucket       string
	key          string
	destination  string
	partial_path string
}

struct DownloadEvent {
	kind        DownloadEventKind
	key         string
	destination string
	downloaded  i64
	total       i64
	message     string
}

struct DownloadSelection {
	key         string
	destination string
}

enum CopyEventKind {
	progress
	completed
	failed
}

struct CopyJob {
	endpoint      string
	access_key    string
	secret_key    string
	bucket        string
	src_key       string
	dst_key       string
	delete_source bool
}

struct CopyEvent {
	kind          CopyEventKind
	src_key       string
	dst_key       string
	copied        i64
	total         i64
	delete_source bool
	// message carries a failure reason, or a warning when a move copied the
	// object but could not delete the original.
	message string
}

struct ListJob {
	endpoint   string
	access_key string
	secret_key string
	bucket     string
	prefix     string
	token      string
	request_id int
}

struct ListEvent {
	request_id    int
	is_truncated  bool
	next_token    string
	error_message string
	entries       []ObjectEntry
}

struct PickerEntry {
	id   string
	text string
}

struct ObjectEntry {
	key     string
	display string
	is_dir  bool
}

@[heap]
struct App {
mut:
	window &ui.Window = unsafe { nil }

	endpoint_box   &ui.TextBox = unsafe { nil }
	access_key_box &ui.TextBox = unsafe { nil }
	secret_key_box &ui.TextBox = unsafe { nil }
	bucket_box     &ui.TextBox = unsafe { nil }

	objects_box            &ui.ListBox = unsafe { nil }
	filter_box             &ui.TextBox = unsafe { nil }
	path_label             &ui.Label   = unsafe { nil }
	page_label             &ui.Label   = unsafe { nil }
	object_key_box         &ui.TextBox = unsafe { nil }
	dest_key_box           &ui.TextBox = unsafe { nil }
	upload_path_box        &ui.TextBox = unsafe { nil }
	upload_selection_label &ui.Label   = unsafe { nil }
	download_to_box        &ui.TextBox = unsafe { nil }
	delete_box             &ui.TextBox = unsafe { nil }

	object_details_label &ui.Label = unsafe { nil }

	upload_queue_label    &ui.Label       = unsafe { nil }
	upload_progress       &ui.ProgressBar = unsafe { nil }
	upload_progress_label &ui.Label       = unsafe { nil }

	download_selection_label &ui.Label       = unsafe { nil }
	download_queue_label     &ui.Label       = unsafe { nil }
	download_progress        &ui.ProgressBar = unsafe { nil }
	download_progress_label  &ui.Label       = unsafe { nil }

	picker_list         &ui.ListBox = unsafe { nil }
	picker_path_label   &ui.Label   = unsafe { nil }
	picker_page_label   &ui.Label   = unsafe { nil }
	picker_status_label &ui.Label   = unsafe { nil }

	endpoint   string
	access_key string
	secret_key string
	bucket     string

	object_filter   string
	current_prefix  string
	all_objects     []ObjectEntry
	page_index      int
	page_tokens     []string
	next_page_token string

	picker_dir         string
	picker_selected_id string
	picker_entries     []PickerEntry
	picker_page        int

	local_upload        string
	staged_upload_files []string
	object_key          string
	dest_key            string
	download_to         string
	delete_confirm      string

	object_details_events chan ObjectDetailsEvent
	object_details_cancel chan bool

	upload_events           chan UploadEvent
	upload_cancel           chan bool
	upload_active           bool
	upload_cancel_requested bool
	upload_queue            []UploadJob
	upload_queue_index      int
	upload_completed        int
	upload_failed           int
	upload_failed_jobs      []UploadJob

	download_events           chan DownloadEvent
	download_cancel           chan bool
	download_active           bool
	download_cancel_requested bool
	staged_downloads          []DownloadSelection
	download_queue            []DownloadJob
	download_queue_index      int
	download_completed        int
	download_failed           int
	download_failed_jobs      []DownloadJob

	copy_events chan CopyEvent
	copy_active bool

	list_events chan ListEvent
	// list_request_id guards against stale responses: every dispatch bumps it,
	// and a reply whose id no longer matches is discarded, so a slow listing can
	// never overwrite the results of a newer one.
	list_request_id int
	list_in_flight  bool
	// pending_status is applied after the next listing completes. Operations
	// that refresh the list as their final step (copy, move, ...) set it so
	// their result message survives the page summary that replaces it.
	pending_status string
	// overwrite_token stores the last write that found an existing remote
	// object. Repeating the same action confirms the overwrite.
	overwrite_token string
	// connected_fingerprint is the endpoint/key/bucket used by the last
	// successful Connect/Refresh. A change resets prefix and pagination so a
	// continuation token from the previous bucket cannot leak into the next.
	connected_fingerprint string

	status       string
	status_label &ui.Label = unsafe { nil }
}

fn main() {
	mut app := &App{
		endpoint:              'https://<ACCOUNT_ID>.r2.cloudflarestorage.com'
		status:                'Not connected'
		page_tokens:           ['']
		object_details_events: chan ObjectDetailsEvent{cap: 16}
		object_details_cancel: chan bool{cap: 1}
		upload_events:         chan UploadEvent{cap: 64}
		upload_cancel:         chan bool{cap: 1}
		download_events:       chan DownloadEvent{cap: 64}
		download_cancel:       chan bool{cap: 1}
		copy_events:           chan CopyEvent{cap: 64}
		list_events:           chan ListEvent{cap: 16}
	}

	app.endpoint_box = ui.textbox(
		id:          'endpoint'
		width:       340
		placeholder: 'S3 endpoint'
		text:        &app.endpoint
	)
	app.access_key_box = ui.textbox(
		id:          'access-key'
		width:       340
		placeholder: 'Access Key ID'
		text:        &app.access_key
	)
	app.secret_key_box = ui.textbox(
		id:          'secret-key'
		width:       340
		placeholder: 'Secret Access Key'
		is_password: true
		text:        &app.secret_key
	)
	app.bucket_box = ui.textbox(
		id:          'bucket'
		width:       340
		placeholder: 'Bucket name'
		text:        &app.bucket
	)
	app.filter_box = ui.textbox(
		id:          'object-filter'
		width:       460
		placeholder: 'Filter current page, then press Enter'
		text:        &app.object_filter
		on_enter:    app.filter_enter
	)
	app.object_key_box = ui.textbox(
		id:          'object-key'
		width:       340
		placeholder: 'Object key, e.g. backup/photo.jpg'
		text:        &app.object_key
	)
	app.dest_key_box = ui.textbox(
		id:          'dest-key'
		width:       340
		placeholder: 'Target key (for copy/rename)'
		text:        &app.dest_key
	)
	app.upload_path_box = ui.textbox(
		id:          'upload-path'
		width:       340
		placeholder: 'Local file path to upload'
		text:        &app.local_upload
	)
	app.download_to_box = ui.textbox(
		id:          'download-to'
		width:       340
		placeholder: 'Auto: your Downloads folder'
		text:        &app.download_to
	)
	app.delete_box = ui.textbox(
		id:          'delete-confirm'
		width:       340
		placeholder: 'Type DELETE to confirm'
		text:        &app.delete_confirm
	)
	app.objects_box = ui.listbox(
		id:         'objects'
		width:      620
		height:     335
		scrollview: true
		on_change:  app.object_selected
		items:      map[string]string{}
	)
	app.object_details_label = ui.label(
		id:     'object-details'
		width:  620
		height: 145
		text:   'Object details\nSelect an object to view details.'
	)
	app.path_label = ui.label(text: 'Path: /')
	app.page_label = ui.label(text: 'Page 1')
	app.upload_queue_label = ui.label(text: 'Upload queue: idle')
	app.upload_progress_label = ui.label(text: 'Upload: idle')
	app.upload_progress = ui.progressbar(
		id:     'upload-progress'
		width:  1080
		height: 14
		min:    0
		max:    100
		val:    0
	)
	app.upload_selection_label = ui.label(text: 'Local files staged: 0')
	app.download_selection_label = ui.label(text: 'Downloads staged: 0')
	app.download_queue_label = ui.label(text: 'Download queue: idle')
	app.download_progress_label = ui.label(text: 'Download: idle')
	app.download_progress = ui.progressbar(
		id:     'download-progress'
		width:  1080
		height: 14
		min:    0
		max:    100
		val:    0
	)
	app.status_label = ui.label(text: app.status)

	app.window = ui.window(
		width:                        1120
		height:                       800
		title:                        'R2Box ${app_version}'
		resizable:                    false
		on_draw:                      app.poll_transfer_events
		on_files_dropped:             app.files_dropped
		enable_dragndrop:             true
		max_dropped_files:            16
		max_dropped_file_path_length: 4096
		children:                     [
			ui.column(
				margin:   ui.Margin{16, 16, 16, 16}
				spacing:  10
				heights:  [ui.compact, ui.stretch, ui.compact]
				children: [ui.label(text: 'R2Box ${app_version} — Cloudflare R2 / S3 client'),
					ui.row(
						spacing:  18
						widths:   [430.0, ui.stretch]
						children: [
							ui.column(
								spacing:  9
								children: [
									ui.label(text: 'Connection'),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.endpoint_box, ui.button(
											text:     'Paste'
											on_click: app.paste_endpoint_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.access_key_box, ui.button(
											text:     'Paste'
											on_click: app.paste_access_key_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.secret_key_box, ui.button(
											text:     'Paste'
											on_click: app.paste_secret_key_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.bucket_box, ui.button(
											text:     'Paste'
											on_click: app.paste_bucket_click
										)]
									),
									ui.button(
										text:     'Connect / Refresh'
										on_click: app.refresh_click
									),
									ui.label(text: 'Object actions'),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.object_key_box, ui.button(
											text:     'Paste'
											on_click: app.paste_object_key_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact]
										children: [app.dest_key_box,
											ui.button(text: 'Copy', on_click: app.copy_click),
											ui.button(
												text:     'Move / Rename'
												on_click: app.move_click
											)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact, ui.compact]
										children: [app.upload_path_box, ui.button(
											text:     'Browse'
											on_click: app.browse_upload_click
										), ui.button(text: 'Upload', on_click: app.upload_click),
											ui.button(
												text:     'Cancel'
												on_click: app.cancel_upload_click
											)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact]
										children: [app.upload_selection_label, ui.button(
											text:     'Clear staged'
											on_click: app.clear_staged_uploads_click
										), ui.button(
											text:     'Retry failed'
											on_click: app.retry_failed_uploads_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.download_to_box, ui.button(
											text:     'Paste'
											on_click: app.paste_download_to_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact, ui.compact]
										children: [app.download_selection_label,
											ui.button(text: 'Add', on_click: app.add_download_click),
											ui.button(
												text:     'Clear'
												on_click: app.clear_staged_downloads_click
											), ui.button(
												text:     'Retry failed'
												on_click: app.retry_failed_downloads_click
											)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact]
										children: [ui.label(text: 'Download queue actions'), ui.button(
											text:     'Download'
											on_click: app.download_click
										), ui.button(
											text:     'Cancel'
											on_click: app.cancel_download_click
										)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact]
										children: [app.delete_box, ui.button(
											text:     'Delete object'
											on_click: app.delete_click
										)]
									),
								]
							),
							ui.column(
								spacing:  8
								heights:  [
									ui.compact,
									ui.compact,
									ui.compact,
									ui.compact,
									ui.stretch,
									ui.compact,
								]
								children: [
									ui.label(text: 'Objects'),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact]
										children: [app.path_label,
											ui.button(text: 'Up', on_click: app.up_click),
											ui.button(text: 'Root', on_click: app.root_click)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact]
										children: [app.filter_box,
											ui.button(text: 'Filter', on_click: app.filter_click),
											ui.button(
												text:     'Clear'
												on_click: app.clear_filter_click
											)]
									),
									ui.row(
										spacing:  8
										widths:   [ui.stretch, ui.compact, ui.compact]
										children: [app.page_label, ui.button(
											text:     'Previous'
											on_click: app.previous_page_click
										), ui.button(text: 'Next', on_click: app.next_page_click)]
									),
									app.objects_box,
									app.object_details_label,
								]
							),
						]
					), ui.column(
						spacing:  4
						children: [
							app.upload_queue_label,
							app.upload_progress_label,
							app.upload_progress,
							app.download_queue_label,
							app.download_progress_label,
							app.download_progress,
							app.status_label,
						]
					)]
			),
		]
	)
	ui.run(app.window)
}

fn cancel_requested(cancel chan bool) bool {
	mut requested := false
	select {
		_ := <-cancel {
			requested = true
		}
		else {
		}
	}
	return requested
}

fn object_size_text(bytes i64) string {
	if bytes < 1024 { return '${bytes} B' }
	kib, mib, gib := i64(1024), i64(1024 * 1024), i64(1024 * 1024 * 1024)
	if bytes < mib { return '${bytes / kib}.${((bytes % kib) * 10) / kib} KiB (${bytes} bytes)' }
	if bytes < gib { return '${bytes / mib}.${((bytes % mib) * 10) / mib} MiB (${bytes} bytes)' }
	return '${bytes / gib}.${((bytes % gib) * 10) / gib} GiB (${bytes} bytes)'
}

fn compact_size_text(bytes i64) string {
	if bytes < 1024 { return '${bytes} B' }
	kib, mib, gib := i64(1024), i64(1024 * 1024), i64(1024 * 1024 * 1024)
	if bytes < mib { return '${bytes / kib}.${((bytes % kib) * 10) / kib} KiB' }
	if bytes < gib { return '${bytes / mib}.${((bytes % mib) * 10) / mib} MiB' }
	return '${bytes / gib}.${((bytes % gib) * 10) / gib} GiB'
}

fn expand_xdg_dir_value(value string, home string) string {
	dollar := '$'
	mut out := value.replace(dollar + '{HOME}', home)
	out = out.replace(dollar + 'HOME', home)
	return out
}

fn endpoint_host(endpoint string) string {
	mut ep := endpoint.trim_space()
	if i := ep.index('://') {
		ep = ep[i + 3..]
	}
	if j := ep.index('/') {
		ep = ep[..j]
	}
	if ep.starts_with('[') {
		if k := ep.index(']') {
			return ep[1..k].to_lower()
		}
	}
	if k := ep.index(':') {
		ep = ep[..k]
	}
	return ep.to_lower()
}

fn endpoint_http_allowed(endpoint string) bool {
	ep := endpoint.trim_space().to_lower()
	if !ep.starts_with('http://') {
		return true
	}
	host := endpoint_host(ep)
	return host == 'localhost' || host == '127.0.0.1' || host == '::1' || host.starts_with('127.')
}

fn endpoint_is_placeholder(endpoint string) bool {
	ep := endpoint.trim_space()
	return ep.contains('<ACCOUNT_ID>') || (ep.contains('<') && ep.contains('>'))
}

fn connection_fingerprint(endpoint string, access_key string, secret_key string, bucket string) string {
	return '${endpoint.trim_space()}\n${access_key.trim_space()}\n${secret_key.trim_space()}\n${bucket.trim_space()}'
}

fn expected_range_len(offset i64, end_offset i64) i64 {
	return end_offset - offset + 1
}

fn range_body_matches(data_len int, offset i64, end_offset i64) bool {
	return i64(data_len) == expected_range_len(offset, end_offset)
}

fn download_folder_from_requested(requested string) string {
	current := requested.trim_space()
	if current == '' {
		return user_download_dir()
	}
	if os.is_dir(current) {
		return current
	}
	parent := os.dir(current)
	if parent != '' && os.is_dir(parent) {
		return parent
	}
	return user_download_dir()
}

fn default_download_path_in(folder string, key string) string {
	mut name := os.file_name(key)
	if name == '' { name = 'r2box-download' }
	return os.join_path(folder, name)
}

fn (mut app App) show_object_details_loading(key string) {
	app.object_details_label.set_text('Object details\nLoading metadata...\nKey: ${key}')
}

fn (mut app App) apply_object_details(event ObjectDetailsEvent) {
	if event.cancelled { return }
	if app.object_key.trim_space() != event.key { return }
	if event.error_message != '' {
		app.object_details_label.set_text('Object details\nCannot load object metadata.\nKey: ${event.key}\nError: ${event.error_message}')
		return
	}
	name := os.file_name(event.key)
	content_type := if event.content_type == '' { '(not provided)' } else { event.content_type }
	modified := if event.last_modified == '' { '(not provided)' } else { event.last_modified }
	etag := if event.etag == '' { '(not provided)' } else { event.etag }
	app.object_details_label.set_text('Object details\nName: ${name}\nSize: ${object_size_text(event.size)}\nContent-Type: ${content_type}\nLast Modified: ${modified}\nETag: ${etag}\nKey: ${event.key}')
}

fn mib_text(bytes i64) string {
	return compact_size_text(bytes)
}

fn progress_percent(downloaded i64, total i64) int {
	if total <= 0 { return 0 }
	mut value := int((downloaded * 100) / total)
	if value < 0 { value = 0 }
	if value > 100 { value = 100 }
	return value
}

fn (mut app App) update_upload_queue_label() {
	total := app.upload_queue.len
	if total == 0 {
		app.upload_queue_label.set_text('Upload queue: idle')
		return
	}
	if !app.upload_active && app.upload_queue_index >= total {
		app.upload_queue_label.set_text('Upload queue: done — ${app.upload_completed} complete, ${app.upload_failed} failed')
		return
	}
	current := if app.upload_queue_index < total { app.upload_queue_index + 1 } else { total }
	name := if app.upload_queue_index < total {
		os.file_name(app.upload_queue[app.upload_queue_index].local_path)
	} else {
		''
	}
	app.upload_queue_label.set_text('Upload queue: ${current}/${total} — ${name} — ${app.upload_completed} complete, ${app.upload_failed} failed')
}

fn (mut app App) preserve_remaining_uploads(start_index int) {
	mut remaining := []string{}
	if start_index < app.upload_queue.len {
		for i in start_index .. app.upload_queue.len {
			path := app.upload_queue[i].local_path
			if path !in remaining { remaining << path }
		}
	}
	app.staged_upload_files = remaining
	app.update_upload_selection_label()
	if start_index < app.upload_queue.len {
		job := app.upload_queue[start_index]
		app.upload_path_box.set_text(job.local_path)
		app.upload_path_box.cursor_pos = job.local_path.runes().len
		app.upload_path_box.insert('')
		app.object_key_box.set_text(job.key)
		app.object_key_box.cursor_pos = job.key.runes().len
		app.object_key_box.insert('')
	} else {
		app.upload_path_box.set_text('')
		app.object_key_box.set_text('')
	}
}

fn (mut app App) stop_upload_queue_cancelled(next_index int, message string) {
	app.upload_active = false
	app.upload_cancel_requested = false
	app.upload_queue_index = next_index
	app.preserve_remaining_uploads(next_index)
	remaining := if next_index < app.upload_queue.len {
		app.upload_queue.len - next_index
	} else {
		0
	}
	app.upload_queue_label.set_text('Upload queue: cancelled — ${app.upload_completed} complete, ${remaining} remaining')
	app.upload_progress_label.set_text('Upload: cancelled')
	app.pending_status = message
	app.reset_pagination()
	app.refresh_objects()
}

fn (mut app App) cancel_upload_click(_ &ui.Button) {
	if !app.upload_active {
		app.set_status('No upload queue is running.')
		return
	}
	if app.upload_cancel_requested {
		app.set_status('Upload cancellation is already requested.')
		return
	}
	app.upload_cancel_requested = true
	select {
		app.upload_cancel <- true {
		}
		else {
		}
	}
	app.upload_progress_label.set_text('Upload: cancel requested...')
	app.set_status('Cancel requested. Waiting for the current upload request/chunk to stop.')
}

fn (mut app App) retry_failed_uploads_click(_ &ui.Button) {
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before retrying uploads.')
		return
	}
	if !app.validate_connection() { return }
	if app.upload_failed_jobs.len == 0 {
		app.set_status('No failed uploads are available to retry.')
		return
	}
	failed := app.upload_failed_jobs.clone()
	mut retry_queue := []UploadJob{cap: failed.len}
	for old_job in failed {
		if !os.is_file(old_job.local_path) {
			app.set_status('Cannot retry uploads: local file no longer exists: ${old_job.local_path}')
			return
		}
		stat_local := os.stat(old_job.local_path) or {
			app.set_status('Cannot retry uploads: cannot read ${old_job.local_path}: ${err.msg()}')
			return
		}
		retry_queue << UploadJob{
			endpoint:   old_job.endpoint
			access_key: old_job.access_key
			secret_key: old_job.secret_key
			bucket:     old_job.bucket
			key:        old_job.key
			local_path: old_job.local_path
			total:      i64(stat_local.size)
		}
	}
	if retry_queue.len == 0 {
		app.set_status('No failed uploads are available to retry.')
		return
	}
	mut retry_keys := []string{cap: retry_queue.len}
	for job in retry_queue {
		retry_keys << job.key
	}
	if !app.confirm_remote_overwrite_with(client_from_upload_job(retry_queue[0]),
		'retry-upload:${retry_keys.join('|')}', retry_keys) {
		return
	}
	app.upload_queue = retry_queue
	app.upload_failed_jobs.clear()
	app.upload_queue_index = 0
	app.upload_completed = 0
	app.upload_failed = 0
	app.upload_cancel_requested = false
	app.staged_upload_files.clear()
	for job in app.upload_queue {
		if job.local_path !in app.staged_upload_files { app.staged_upload_files << job.local_path }
	}
	app.update_upload_selection_label()
	first_job := app.upload_queue[0]
	app.upload_path_box.set_text(first_job.local_path)
	app.upload_path_box.cursor_pos = first_job.local_path.runes().len
	app.upload_path_box.insert('')
	app.object_key_box.set_text(first_job.key)
	app.object_key_box.cursor_pos = first_job.key.runes().len
	app.object_key_box.insert('')
	app.upload_active = true
	app.upload_progress.val = 0
	app.update_upload_queue_label()
	app.set_status('Retrying ${app.upload_queue.len} failed upload(s).')
	app.start_current_upload_job()
}

fn (mut app App) start_current_upload_job() {
	if app.upload_queue_index >= app.upload_queue.len {
		app.finish_upload_queue()
		return
	}
	job := app.upload_queue[app.upload_queue_index]
	app.upload_cancel = chan bool{cap: 1}
	app.upload_progress.val = 0
	app.upload_progress_label.set_text('Upload: preparing ${os.file_name(job.local_path)}...')
	app.update_upload_queue_label()
	app.set_status('Uploading ${app.upload_queue_index + 1}/${app.upload_queue.len}: ${job.key}')
	spawn upload_worker(job, app.upload_events, app.upload_cancel)
}

fn (mut app App) finish_upload_queue() {
	total := app.upload_queue.len
	app.upload_active = false
	app.upload_cancel_requested = false
	app.upload_queue_index = total
	app.staged_upload_files.clear()
	app.update_upload_selection_label()
	app.update_upload_queue_label()
	app.upload_path_box.set_text('')
	app.object_key_box.set_text('')
	app.reset_pagination()
	if app.upload_failed == 0 {
		app.upload_progress.val = 100
		app.upload_progress_label.set_text('Upload: queue complete')
		app.pending_status = 'Upload queue complete: ${app.upload_completed}/${total} uploaded.'
	} else {
		app.upload_progress_label.set_text('Upload: queue finished with ${app.upload_failed} failure(s)')
		app.pending_status = 'Upload queue finished: ${app.upload_completed} complete, ${app.upload_failed} failed. Retry failed is available.'
	}
	app.refresh_objects()
}

fn (mut app App) apply_upload_event(event UploadEvent) {
	match event.kind {
		.progress {
			percent := progress_percent(event.uploaded, event.total)
			app.upload_progress.val = percent
			app.upload_progress_label.set_text('Upload: ${percent}% — ${mib_text(event.uploaded)} / ${mib_text(event.total)}')
			app.status_label.set_text('Uploading ${app.upload_queue_index + 1}/${app.upload_queue.len}: ${event.key}')
		}
		.completed {
			app.upload_progress.val = 100
			app.upload_progress_label.set_text('Upload: complete — ${mib_text(event.total)}')
			app.upload_completed++
			app.upload_queue_index++
			if app.upload_cancel_requested {
				app.stop_upload_queue_cancelled(app.upload_queue_index,
					'Upload cancellation took effect after the current object completed.')
			} else if app.upload_queue_index < app.upload_queue.len {
				app.start_current_upload_job()
			} else {
				app.finish_upload_queue()
			}
		}
		.failed {
			percent := progress_percent(event.uploaded, event.total)
			app.upload_progress.val = percent
			if event.total > 0 {
				app.upload_progress_label.set_text('Upload: failed at ${percent}% — ${mib_text(event.uploaded)} / ${mib_text(event.total)}')
			} else {
				app.upload_progress_label.set_text('Upload: failed')
			}
			if app.upload_queue_index < app.upload_queue.len {
				app.upload_failed_jobs << app.upload_queue[app.upload_queue_index]
			}
			app.upload_failed++
			app.upload_queue_index++
			if app.upload_cancel_requested {
				app.stop_upload_queue_cancelled(app.upload_queue_index,
					'Upload queue stopped after the current upload failed while cancellation was requested.')
			} else if app.upload_queue_index < app.upload_queue.len {
				app.start_current_upload_job()
			} else {
				app.finish_upload_queue()
			}
		}
		.cancelled {
			app.stop_upload_queue_cancelled(app.upload_queue_index, if event.message == '' {
				'Upload cancelled.'
			} else {
				event.message
			})
		}
	}
}

fn (mut app App) update_download_selection_label() {
	app.download_selection_label.set_text('Downloads staged: ${app.staged_downloads.len}')
}

fn (mut app App) update_download_queue_label() {
	total := app.download_queue.len
	if total == 0 {
		app.download_queue_label.set_text('Download queue: idle')
		return
	}
	if !app.download_active && app.download_queue_index >= total {
		app.download_queue_label.set_text('Download queue: done — ${app.download_completed} complete, ${app.download_failed} failed')
		return
	}
	current := if app.download_queue_index < total { app.download_queue_index + 1 } else { total }
	name := if app.download_queue_index < total {
		os.file_name(app.download_queue[app.download_queue_index].key)
	} else {
		''
	}
	app.download_queue_label.set_text('Download queue: ${current}/${total} — ${name} — ${app.download_completed} complete, ${app.download_failed} failed')
}

fn resolve_download_destination(key string, requested string) string {
	mut destination := requested.trim_space()
	if destination == '' { return default_download_path(key) }
	if os.is_dir(destination) { return os.join_path(destination, os.file_name(key)) }
	return destination
}

fn (mut app App) stage_download(key string, requested_destination string) bool {
	clean_key := key.trim_space()
	if clean_key == '' {
		app.set_status('Error: object key is empty.')
		return false
	}
	destination := resolve_download_destination(clean_key, requested_destination)
	parent_dir := os.dir(destination)
	if !os.is_dir(parent_dir) {
		app.set_status('Download folder does not exist: ${parent_dir}')
		return false
	}
	if os.exists(destination) {
		app.set_status('Cannot stage download: destination already exists.')
		return false
	}
	for item in app.staged_downloads {
		if item.key == clean_key {
			app.set_status('This object is already staged for download.')
			return false
		}
		if item.destination == destination {
			app.set_status('Cannot stage download: another object uses the same local destination.')
			return false
		}
	}
	app.staged_downloads << DownloadSelection{
		key:         clean_key
		destination: destination
	}
	app.download_to_box.set_text(destination)
	app.download_to_box.cursor_pos = destination.runes().len
	app.download_to_box.insert('')
	app.update_download_selection_label()
	app.set_status('Staged download ${app.staged_downloads.len}: ${clean_key} → ${destination}')
	return true
}

fn (mut app App) add_download_click(_ &ui.Button) {
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before staging downloads.')
		return
	}
	if !app.validate_connection() { return }
	app.stage_download(app.object_key, app.download_to)
}

fn (mut app App) clear_staged_downloads_click(_ &ui.Button) {
	if app.download_active {
		app.set_status('Cannot clear staged downloads while the queue is running.')
		return
	}
	app.staged_downloads.clear()
	app.update_download_selection_label()
	app.download_queue.clear()
	app.download_queue_index = 0
	app.download_completed = 0
	app.download_failed = 0
	app.download_failed_jobs.clear()
	app.update_download_queue_label()
	app.set_status('Staged downloads cleared.')
}

fn (mut app App) fail_current_download_before_start(message string) {
	if app.download_queue_index < app.download_queue.len {
		app.download_failed_jobs << app.download_queue[app.download_queue_index]
	}
	app.download_failed++
	app.download_queue_index++
	app.download_progress_label.set_text('Download: skipped / failed')
	app.set_status(message)
	if app.download_queue_index < app.download_queue.len {
		app.start_current_download_job()
	} else {
		app.finish_download_queue()
	}
}

fn (mut app App) preserve_remaining_downloads(start_index int) {
	mut remaining := []DownloadSelection{}
	if start_index < app.download_queue.len {
		for i in start_index .. app.download_queue.len {
			job := app.download_queue[i]
			remaining << DownloadSelection{
				key:         job.key
				destination: job.destination
			}
		}
	}
	app.staged_downloads = remaining
	app.update_download_selection_label()
	if start_index < app.download_queue.len {
		job := app.download_queue[start_index]
		app.object_key_box.set_text(job.key)
		app.object_key_box.cursor_pos = job.key.runes().len
		app.object_key_box.insert('')
		app.download_to_box.set_text(job.destination)
		app.download_to_box.cursor_pos = job.destination.runes().len
		app.download_to_box.insert('')
	}
}

fn (mut app App) stop_download_queue_cancelled(next_index int, message string) {
	app.download_active = false
	app.download_cancel_requested = false
	app.download_queue_index = next_index
	app.preserve_remaining_downloads(next_index)
	remaining := if next_index < app.download_queue.len {
		app.download_queue.len - next_index
	} else {
		0
	}
	app.download_queue_label.set_text('Download queue: cancelled — ${app.download_completed} complete, ${remaining} remaining')
	app.download_progress_label.set_text('Download: cancelled')
	app.set_status(message)
}

fn (mut app App) cancel_download_click(_ &ui.Button) {
	if !app.download_active {
		app.set_status('No download queue is running.')
		return
	}
	if app.download_cancel_requested {
		app.set_status('Download cancellation is already requested.')
		return
	}
	app.download_cancel_requested = true
	select {
		app.download_cancel <- true {
		}
		else {
		}
	}
	app.download_progress_label.set_text('Download: cancel requested...')
	app.set_status('Cancel requested. Waiting for the current download chunk/request to stop.')
}

fn (mut app App) retry_failed_downloads_click(_ &ui.Button) {
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before retrying downloads.')
		return
	}
	if !app.validate_connection() { return }
	if app.download_failed_jobs.len == 0 {
		app.set_status('No failed downloads are available to retry.')
		return
	}
	failed := app.download_failed_jobs.clone()
	mut retry_queue := []DownloadJob{cap: failed.len}
	for old_job in failed {
		parent_dir := os.dir(old_job.destination)
		if !os.is_dir(parent_dir) {
			app.set_status('Cannot retry downloads: folder no longer exists: ${parent_dir}')
			return
		}
		retry_queue << DownloadJob{
			endpoint:     old_job.endpoint
			access_key:   old_job.access_key
			secret_key:   old_job.secret_key
			bucket:       old_job.bucket
			key:          old_job.key
			destination:  old_job.destination
			partial_path: '${old_job.destination}.part'
		}
	}
	if retry_queue.len == 0 {
		app.set_status('No failed downloads are available to retry.')
		return
	}
	app.download_queue = retry_queue
	app.download_failed_jobs.clear()
	app.download_queue_index = 0
	app.download_completed = 0
	app.download_failed = 0
	app.download_cancel_requested = false
	app.staged_downloads.clear()
	for job in app.download_queue {
		app.staged_downloads << DownloadSelection{
			key:         job.key
			destination: job.destination
		}
	}
	app.update_download_selection_label()
	first_job := app.download_queue[0]
	app.object_key_box.set_text(first_job.key)
	app.object_key_box.cursor_pos = first_job.key.runes().len
	app.object_key_box.insert('')
	app.download_to_box.set_text(first_job.destination)
	app.download_to_box.cursor_pos = first_job.destination.runes().len
	app.download_to_box.insert('')
	app.download_active = true
	app.download_progress.val = 0
	app.update_download_queue_label()
	app.set_status('Retrying ${app.download_queue.len} failed download(s).')
	app.start_current_download_job()
}

fn (mut app App) start_current_download_job() {
	if app.download_queue_index >= app.download_queue.len {
		app.finish_download_queue()
		return
	}
	job := app.download_queue[app.download_queue_index]
	app.download_cancel = chan bool{cap: 1}
	if os.exists(job.destination) {
		app.fail_current_download_before_start('Skipping ${job.key}: destination already exists.')
		return
	}
	parent_dir := os.dir(job.destination)
	if !os.is_dir(parent_dir) {
		app.fail_current_download_before_start('Skipping ${job.key}: download folder does not exist: ${parent_dir}')
		return
	}
	if os.exists(job.partial_path) {
		os.rm(job.partial_path) or {
			app.fail_current_download_before_start('Skipping ${job.key}: cannot replace old partial file: ${err.msg()}')
			return
		}
	}
	app.download_progress.val = 0
	app.download_progress_label.set_text('Download: preparing ${os.file_name(job.key)}...')
	app.update_download_queue_label()
	app.set_status('Downloading ${app.download_queue_index + 1}/${app.download_queue.len}: ${job.key}')
	spawn download_worker(job, app.download_events, app.download_cancel)
}

fn (mut app App) finish_download_queue() {
	total := app.download_queue.len
	app.download_active = false
	app.download_cancel_requested = false
	app.download_queue_index = total
	app.staged_downloads.clear()
	app.update_download_selection_label()
	app.update_download_queue_label()
	if app.download_failed == 0 {
		app.download_progress.val = 100
		app.download_progress_label.set_text('Download: queue complete')
		app.set_status('Download queue complete: ${app.download_completed}/${total} downloaded.')
	} else {
		app.download_progress_label.set_text('Download: queue finished with ${app.download_failed} failure(s)')
		app.set_status('Download queue finished: ${app.download_completed} complete, ${app.download_failed} failed. Retry failed is available.')
	}
}

fn (mut app App) apply_download_event(event DownloadEvent) {
	match event.kind {
		.progress {
			percent := progress_percent(event.downloaded, event.total)
			app.download_progress.val = percent
			app.download_progress_label.set_text('Download: ${percent}% — ${mib_text(event.downloaded)} / ${mib_text(event.total)}')
			app.status_label.set_text('Downloading ${app.download_queue_index + 1}/${app.download_queue.len}: ${event.key}')
		}
		.completed {
			app.download_progress.val = 100
			app.download_progress_label.set_text('Download: complete — ${mib_text(event.total)}')
			app.download_completed++
			app.download_queue_index++
			if app.download_cancel_requested {
				app.stop_download_queue_cancelled(app.download_queue_index,
					'Download cancellation took effect after the current object completed.')
			} else if app.download_queue_index < app.download_queue.len {
				app.start_current_download_job()
			} else {
				app.finish_download_queue()
			}
		}
		.failed {
			percent := progress_percent(event.downloaded, event.total)
			app.download_progress.val = percent
			if event.total > 0 {
				app.download_progress_label.set_text('Download: failed at ${percent}% — ${mib_text(event.downloaded)} / ${mib_text(event.total)}')
			} else {
				app.download_progress_label.set_text('Download: failed')
			}
			if app.download_queue_index < app.download_queue.len {
				app.download_failed_jobs << app.download_queue[app.download_queue_index]
			}
			app.download_failed++
			app.download_queue_index++
			if app.download_cancel_requested {
				app.stop_download_queue_cancelled(app.download_queue_index,
					'Download queue stopped after the current download failed while cancellation was requested.')
			} else if app.download_queue_index < app.download_queue.len {
				app.start_current_download_job()
			} else {
				app.finish_download_queue()
			}
		}
		.cancelled {
			app.stop_download_queue_cancelled(app.download_queue_index, if event.message == '' {
				'Download cancelled. Partial file kept when data had already been written.'
			} else {
				event.message
			})
		}
	}
}

fn (mut app App) poll_transfer_events(_ &ui.Window) {
	mut changed := false
	for {
		select {
			event := <-app.object_details_events {
				app.apply_object_details(event)
				changed = true
			}
			else {
				break
			}
		}
	}
	for {
		select {
			event := <-app.upload_events {
				app.apply_upload_event(event)
				changed = true
			}
			else {
				break
			}
		}
	}
	for {
		select {
			event := <-app.download_events {
				app.apply_download_event(event)
				changed = true
			}
			else {
				break
			}
		}
	}
	for {
		select {
			event := <-app.copy_events {
				app.apply_copy_event(event)
				changed = true
			}
			else {
				break
			}
		}
	}
	for {
		select {
			event := <-app.list_events {
				app.apply_list_event(event)
				changed = true
			}
			else {
				break
			}
		}
	}
	if changed { app.window.refresh() }
}

fn read_clipboard() string {
	result := os.exec(['xclip', '-selection', 'clipboard', '-o'])
	if result.exit_code != 0 { return '' }
	return result.output.trim_space()
}

fn (mut app App) paste_endpoint_click(_ &ui.Button) {
	value := read_clipboard()
	if value == '' {
		app.set_status('Clipboard is empty or xclip failed.')
		return
	}
	app.endpoint_box.set_text(value)
	app.endpoint_box.cursor_pos = value.runes().len
	app.endpoint_box.insert('')
	app.set_status('Endpoint pasted.')
}

fn (mut app App) paste_access_key_click(_ &ui.Button) {
	value := read_clipboard()
	if value == '' {
		app.set_status('Clipboard is empty or xclip failed.')
		return
	}
	app.access_key_box.set_text(value)
	app.access_key_box.cursor_pos = value.runes().len
	app.access_key_box.insert('')
	app.set_status('Access Key pasted.')
}

fn (mut app App) paste_secret_key_click(_ &ui.Button) {
	value := read_clipboard()
	if value == '' {
		app.set_status('Clipboard is empty or xclip failed.')
		return
	}
	app.secret_key_box.set_text(value)
	app.secret_key_box.cursor_pos = value.runes().len
	app.secret_key_box.insert('')
	app.set_status('Secret Key pasted.')
}

fn (mut app App) paste_bucket_click(_ &ui.Button) {
	value := read_clipboard()
	if value == '' {
		app.set_status('Clipboard is empty or xclip failed.')
		return
	}
	app.bucket_box.set_text(value)
	app.bucket_box.cursor_pos = value.runes().len
	app.bucket_box.insert('')
	app.set_status('Bucket pasted.')
}

fn (mut app App) paste_object_key_click(_ &ui.Button) {
	value := read_clipboard()
	if value == '' {
		app.set_status('Clipboard is empty or xclip failed.')
		return
	}
	app.object_key_box.set_text(value)
	app.object_key_box.cursor_pos = value.runes().len
	app.object_key_box.insert('')
	app.set_status('Object key pasted.')
}

fn (mut app App) paste_download_to_click(_ &ui.Button) {
	value := read_clipboard()
	if value == '' {
		app.set_status('Clipboard is empty or xclip failed.')
		return
	}
	app.download_to_box.set_text(value)
	app.download_to_box.cursor_pos = value.runes().len
	app.download_to_box.insert('')
	app.set_status('Download path pasted.')
}

fn (mut app App) close_file_picker() {
	if unsafe { app.window.child_window == 0 } { return }
	for mut child in app.window.child_window.children {
		child.cleanup()
	}
	app.window.child_window = &ui.Window(unsafe { nil })
	app.window.update_layout()
}

fn (mut app App) set_picker_status(message string) {
	if unsafe { app.picker_status_label == 0 } { return }
	app.picker_status_label.set_text(message)
}

fn (mut app App) render_file_picker_page() {
	app.picker_selected_id = ''
	app.picker_list.clear()
	app.picker_list.add_item(picker_spacer_id, '')
	total := app.picker_entries.len
	if total == 0 {
		app.picker_list.add_item('', '(folder is empty)')
		app.picker_page_label.set_text('Page 1 / 1')
		app.set_picker_status('Folder is empty.')
		return
	}
	page_count := (total + picker_page_size - 1) / picker_page_size
	if app.picker_page < 0 { app.picker_page = 0 }
	if app.picker_page >= page_count { app.picker_page = page_count - 1 }
	start_at := app.picker_page * picker_page_size
	mut end_at := start_at + picker_page_size
	if end_at > total { end_at = total }
	for i in start_at .. end_at {
		entry := app.picker_entries[i]
		app.picker_list.add_item(entry.id, entry.text)
	}
	app.picker_page_label.set_text('Page ${app.picker_page + 1} / ${page_count}')
	app.set_picker_status('Showing ${start_at + 1}-${end_at} of ${total} item(s).')
}

fn (mut app App) refresh_file_picker() {
	if app.picker_dir == '' || !os.is_dir(app.picker_dir) { app.picker_dir = os.home_dir() }
	app.picker_path_label.set_text('Path: ${app.picker_dir}')
	app.picker_entries.clear()
	app.picker_selected_id = ''
	entries := os.ls(app.picker_dir) or {
		app.set_picker_status('Cannot open folder: ${err.msg()}')
		return
	}
	mut dirs := []string{}
	mut files := []string{}
	for name in entries {
		full_path := os.join_path(app.picker_dir, name)
		if os.is_dir(full_path) {
			dirs << name
		} else if os.is_file(full_path) {
			files << name
		}
	}
	// Sort with the stdlib. The previous hand-rolled quicksort used the last
	// element as pivot, so an already-ordered directory listing degraded to
	// O(n^2) with O(n) recursion depth (measured: 66.5 s for 20k sorted names,
	// versus 29 ms here). `os.ls` returns raw readdir() order, which is
	// creation-ordered (often alphabetical) on tmpfs/vfat/network mounts.
	if dirs.len > 1 { dirs.sort() }
	if files.len > 1 { files.sort() }
	for name in dirs {
		app.picker_entries << PickerEntry{
			id:   'dir:${os.join_path(app.picker_dir, name)}'
			text: '[DIR] ${name}/'
		}
	}
	for name in files {
		app.picker_entries << PickerEntry{
			id:   'file:${os.join_path(app.picker_dir, name)}'
			text: name
		}
	}
	app.render_file_picker_page()
}

fn unique_file_paths(paths []string) []string {
	mut result := []string{}
	mut seen := map[string]bool{}
	for path in paths {
		clean := path.trim_space()
		if clean != '' && !seen[clean] {
			result << clean
			seen[clean] = true
		}
	}
	return result
}

fn (mut app App) update_upload_selection_label() {
	app.upload_selection_label.set_text('Local files staged: ${app.staged_upload_files.len}')
}

fn (mut app App) stage_upload_files(paths []string, source string) bool {
	candidates := unique_file_paths(paths)
	if candidates.len == 0 {
		app.set_status('${source}: no files selected.')
		return false
	}
	for path in candidates {
		if !os.is_file(path) {
			if os.is_dir(path) {
				app.set_status('${source}: folders are not supported. Select files only.')
			} else {
				app.set_status('${source}: local file does not exist: ${path}')
			}
			return false
		}
	}
	mut added := 0
	mut preview := ''
	for path in candidates {
		preview = path
		if path !in app.staged_upload_files {
			app.staged_upload_files << path
			added++
		}
	}
	if preview == '' { return false }
	app.upload_path_box.set_text(preview)
	app.upload_path_box.cursor_pos = preview.runes().len
	app.upload_path_box.insert('')
	if app.staged_upload_files.len == 1 {
		key := app.current_prefix + os.file_name(preview)
		app.object_key_box.set_text(key)
		app.object_key_box.cursor_pos = key.runes().len
		app.object_key_box.insert('')
	} else {
		app.object_key_box.set_text('')
	}
	app.object_details_label.set_text('Object details\nSelect an object to view details.')
	app.update_upload_selection_label()
	if added == 0 {
		app.set_status('${source}: selected file(s) were already staged.')
	} else if app.staged_upload_files.len == 1 {
		app.set_status('${source}: ${os.file_name(preview)} staged. Click Upload or Browse again to add more.')
	} else {
		app.set_status('${source}: ${app.staged_upload_files.len} files staged. Click Upload to start the sequential queue.')
	}
	return true
}

fn (mut app App) clear_staged_uploads_click(_ &ui.Button) {
	if app.upload_active {
		app.set_status('Cannot clear staged files while the upload queue is running.')
		return
	}
	app.staged_upload_files.clear()
	app.upload_path_box.set_text('')
	app.object_key_box.set_text('')
	app.update_upload_selection_label()
	app.set_status('Staged upload files cleared.')
}

fn (mut app App) prepare_upload_file(path string, source string) bool {
	return app.stage_upload_files([path], source)
}

fn (mut app App) files_dropped(_ &ui.Window, _ ui.MouseEvent) {
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before dropping files.')
		return
	}
	if unsafe { app.window.child_window != 0 } {
		app.set_status('Close the file picker before dropping files onto R2Box.')
		return
	}
	count := ui.get_num_dropped_files()
	if count <= 0 { return }
	mut paths := []string{cap: count}
	for i in 0 .. count {
		paths << ui.get_dropped_file_path(i)
	}
	app.stage_upload_files(paths, 'Dropped files')
	if count >= 16 {
		app.set_status('${app.status} Drop is limited to 16 files; extra files were ignored.')
	}
}

fn (mut app App) browse_upload_click(_ &ui.Button) {
	mut start_dir := os.home_dir()
	current := app.local_upload.trim_space()
	if current != '' {
		if os.is_dir(current) {
			start_dir = current
		} else if os.is_file(current) {
			start_dir = os.dir(current)
		}
	}
	app.picker_dir = start_dir
	app.picker_path_label = ui.label(text: 'Path: ${app.picker_dir}')
	app.picker_page = 0
	app.picker_page_label = ui.label(text: 'Page 1 / 1')
	app.picker_status_label = ui.label(text: 'Loading...')
	app.picker_list = ui.listbox(
		id:         'local-file-picker'
		width:      1040
		height:     382
		scrollview: false
		on_change:  app.file_picker_changed
		items:      map[string]string{}
	)
	app.window.child_window(
		title:    'Select file'
		children: [
			ui.column(
				margin:   ui.Margin{18, 18, 18, 18}
				spacing:  10
				heights:  [ui.compact, ui.compact, 382.0, ui.compact, ui.compact, ui.compact]
				children: [ui.label(text: 'Select a local file to upload'), ui.row(
					spacing:  8
					widths:   [ui.stretch, ui.compact, ui.compact]
					children: [app.picker_path_label, ui.button(
						text:     'Up'
						on_click: app.file_picker_up_click
					), ui.button(text: 'Home', on_click: app.file_picker_home_click)]
				), app.picker_list, ui.row(
					spacing:  8
					widths:   [ui.stretch, ui.compact, ui.compact]
					children: [app.picker_page_label,
						ui.button(text: 'Previous', on_click: app.file_picker_previous_click),
						ui.button(text: 'Next', on_click: app.file_picker_next_click)]
				), app.picker_status_label, ui.row(
					spacing:  8
					widths:   [ui.stretch, ui.compact, ui.compact]
					children: [ui.label(text: 'Select a folder to open it, or a file to use it.'),
						ui.button(text: 'Cancel', on_click: app.file_picker_cancel_click),
						ui.button(text: 'Open / Select', on_click: app.file_picker_select_click)]
				)]
			),
		]
	)
	app.window.update_layout()
	app.picker_list.text_offset_y = 0
	app.refresh_file_picker()
}

fn (mut app App) file_picker_changed(list &ui.ListBox) {
	id, text := list.selected_item()
	if id == '' || id == picker_spacer_id {
		app.picker_selected_id = ''
		return
	}
	app.picker_selected_id = id
	if id.starts_with('dir:') {
		app.set_picker_status('Folder selected: ${text}')
	} else if id.starts_with('file:') {
		app.set_picker_status('File selected: ${text}')
	}
}

fn (mut app App) file_picker_previous_click(_ &ui.Button) {
	if app.picker_page <= 0 {
		app.set_picker_status('Already on the first page.')
		return
	}
	app.picker_page--
	app.render_file_picker_page()
}

fn (mut app App) file_picker_next_click(_ &ui.Button) {
	page_count := if app.picker_entries.len == 0 {
		1
	} else {
		(app.picker_entries.len + picker_page_size - 1) / picker_page_size
	}
	if app.picker_page + 1 >= page_count {
		app.set_picker_status('Already on the last page.')
		return
	}
	app.picker_page++
	app.render_file_picker_page()
}

fn (mut app App) file_picker_up_click(_ &ui.Button) {
	parent := os.dir(app.picker_dir)
	if parent == app.picker_dir {
		app.set_picker_status('Already at filesystem root.')
		return
	}
	app.picker_dir = parent
	app.picker_page = 0
	app.refresh_file_picker()
}

fn (mut app App) file_picker_home_click(_ &ui.Button) {
	app.picker_dir = os.home_dir()
	app.picker_page = 0
	app.refresh_file_picker()
}

fn (mut app App) file_picker_cancel_click(_ &ui.Button) {
	app.close_file_picker()
	app.set_status('File selection cancelled.')
}

fn (mut app App) file_picker_select_click(_ &ui.Button) {
	id := app.picker_selected_id
	if id == '' || id == picker_spacer_id {
		app.set_picker_status('Select a file or folder first.')
		return
	}
	if id.starts_with('dir:') {
		path := id[4..]
		if !os.is_dir(path) {
			app.set_picker_status('Folder no longer exists.')
			return
		}
		app.picker_dir = path
		app.picker_page = 0
		app.refresh_file_picker()
		return
	}
	if id.starts_with('file:') {
		path := id[5..]
		if !app.prepare_upload_file(path, 'Selected file') {
			app.set_picker_status('File could not be selected.')
			return
		}
		app.picker_selected_id = ''
		app.close_file_picker()
	}
}

fn (app &App) new_s3_client() s3.Client {
	return s3.new_client(s3.Credentials{
		endpoint:          app.endpoint.trim_space()
		access_key_id:     app.access_key.trim_space()
		secret_access_key: app.secret_key.trim_space()
		bucket:            app.bucket.trim_space()
	})
}

fn (app &App) writes_blocked() bool {
	return app.upload_active || app.download_active || app.copy_active
}

fn (app &App) current_fingerprint() string {
	return connection_fingerprint(app.endpoint, app.access_key, app.secret_key, app.bucket)
}

fn client_from_upload_job(job UploadJob) s3.Client {
	return s3.new_client(s3.Credentials{
		endpoint:          job.endpoint
		access_key_id:     job.access_key
		secret_access_key: job.secret_key
		bucket:            job.bucket
	})
}

fn (mut app App) confirm_remote_overwrite(token string, keys []string) bool {
	return app.confirm_remote_overwrite_with(app.new_s3_client(), token, keys)
}

fn (mut app App) confirm_remote_overwrite_with(client s3.Client, token string, keys []string) bool {
	mut existing := []string{}
	for key in keys {
		exists := client.exists(key) or {
			app.set_status('Cannot check whether ${key} already exists: ${err.msg()}')
			return false
		}
		if exists {
			existing << key
		}
	}
	if existing.len == 0 {
		app.overwrite_token = ''
		return true
	}
	if app.overwrite_token == token {
		app.overwrite_token = ''
		return true
	}
	app.overwrite_token = token
	app.set_status('Remote object already exists: ${existing.join(', ')}. Repeat the same action to overwrite.')
	return false
}

fn (mut app App) validate_connection() bool {
	if app.endpoint.trim_space() == '' {
		app.set_status('Error: endpoint is empty.')
		return false
	}
	if endpoint_is_placeholder(app.endpoint) {
		app.set_status('Error: replace the endpoint placeholder with your real S3/R2 URL.')
		return false
	}
	if !endpoint_http_allowed(app.endpoint) {
		app.set_status('Error: http:// endpoints are allowed only for localhost. Use https:// for remote storage.')
		return false
	}
	if app.access_key.trim_space() == '' {
		app.set_status('Error: Access Key ID is empty.')
		return false
	}
	if app.secret_key.trim_space() == '' {
		app.set_status('Error: Secret Access Key is empty.')
		return false
	}
	if app.bucket.trim_space() == '' {
		app.set_status('Error: bucket name is empty.')
		return false
	}
	return true
}

fn (mut app App) set_status(message string) {
	app.status = message
	app.status_label.set_text(message)
}

fn user_download_dir() string {
	home := os.home_dir()
	config_dir := os.config_dir() or { os.join_path(home, '.config') }
	user_dirs_file := os.join_path(config_dir, 'user-dirs.dirs')
	if os.is_file(user_dirs_file) {
		content := os.read_file(user_dirs_file) or { '' }
		for raw_line in content.split_into_lines() {
			line := raw_line.trim_space()
			if !line.starts_with('XDG_DOWNLOAD_DIR=') {
				continue
			}
			mut value := line.all_after('=').trim_space()
			if value.starts_with('"') && value.ends_with('"') && value.len >= 2 {
				value = value[1..value.len - 1]
			}
			value = expand_xdg_dir_value(value, home)
			if os.is_dir(value) { return value }
		}
	}
	fallback := os.join_path(home, 'Downloads')
	if os.is_dir(fallback) { return fallback }
	return home
}

fn default_download_path(key string) string {
	return default_download_path_in(user_download_dir(), key)
}

fn (mut app App) set_download_path_for_key(key string) {
	folder := download_folder_from_requested(app.download_to)
	path := default_download_path_in(folder, key)
	app.download_to_box.set_text(path)
	app.download_to_box.cursor_pos = path.runes().len
	app.download_to_box.insert('')
}

fn browser_path(prefix string) string {
	if prefix == '' { return '/' }
	return '/${prefix}'
}

fn relative_browser_name(key string, prefix string) string {
	if prefix != '' && key.starts_with(prefix) { return key[prefix.len..] }
	return key
}

fn (mut app App) update_path_label() {
	app.path_label.set_text('Path: ${browser_path(app.current_prefix)}')
}

fn (mut app App) update_page_label() {
	app.page_label.set_text('Page ${app.page_index + 1}')
}

fn (mut app App) reset_pagination() {
	app.page_index = 0
	app.page_tokens = ['']
	app.next_page_token = ''
	app.update_page_label()
}

fn (app &App) current_page_token() string {
	if app.page_index >= 0 && app.page_index < app.page_tokens.len {
		return app.page_tokens[app.page_index]
	}
	return ''
}

fn (mut app App) previous_page_click(_ &ui.Button) {
	if app.list_in_flight {
		app.set_status('Still loading the current page.')
		return
	}
	if app.page_index <= 0 {
		app.set_status('Already on the first page.')
		return
	}
	app.page_index--
	app.object_key_box.set_text('')
	app.update_page_label()
	app.refresh_objects()
}

fn (mut app App) next_page_click(_ &ui.Button) {
	// Pagination tokens are produced by the listing worker, so a page change
	// must wait for the current listing to report its next-page token.
	if app.list_in_flight {
		app.set_status('Still loading the current page.')
		return
	}
	if app.next_page_token == '' {
		app.set_status('No next page.')
		return
	}
	next_index := app.page_index + 1
	if next_index < app.page_tokens.len {
		app.page_tokens[next_index] = app.next_page_token
	} else {
		app.page_tokens << app.next_page_token
	}
	app.page_index = next_index
	app.object_key_box.set_text('')
	app.update_page_label()
	app.refresh_objects()
}

fn (mut app App) render_object_list() {
	app.objects_box.clear()
	needle := app.object_filter.trim_space().to_lower()
	mut shown := 0
	for entry in app.all_objects {
		if needle != '' && !entry.key.to_lower().contains(needle) && !entry.display.to_lower().contains(needle) {
			continue
		}
		id := if entry.is_dir { 'dir:${entry.key}' } else { 'obj:${entry.key}' }
		app.objects_box.add_item(id, entry.display)
		shown++
	}
	if app.all_objects.len == 0 {
		app.objects_box.add_item('', if app.current_prefix == '' {
			'(bucket is empty)'
		} else {
			'(folder is empty)'
		})
		return
	}
	if shown == 0 { app.objects_box.add_item('', '(no matching items)') }
}

fn (mut app App) apply_filter() {
	app.render_object_list()
	app.object_key_box.set_text('')
	needle := app.object_filter.trim_space()
	if needle == '' {
		app.set_status('Page ${app.page_index + 1}: showing all ${app.all_objects.len} item(s) in ${browser_path(app.current_prefix)}.')
		return
	}
	mut matches := 0
	lower_needle := needle.to_lower()
	for entry in app.all_objects {
		if entry.key.to_lower().contains(lower_needle)
			|| entry.display.to_lower().contains(lower_needle) {
			matches++
		}
	}
	app.set_status('Page ${app.page_index + 1} filter "${needle}": ${matches} of ${app.all_objects.len} item(s) in ${browser_path(app.current_prefix)}.')
}

fn (mut app App) filter_enter(_ &ui.TextBox) {
	app.apply_filter()
}

fn (mut app App) filter_click(_ &ui.Button) {
	app.apply_filter()
}

fn (mut app App) clear_filter_click(_ &ui.Button) {
	app.filter_box.set_text('')
	app.render_object_list()
	app.object_key_box.set_text('')
	app.set_status('Page ${app.page_index + 1}: showing all ${app.all_objects.len} item(s) in ${browser_path(app.current_prefix)}.')
}

fn (mut app App) navigate_to(prefix string) {
	app.current_prefix = prefix
	app.filter_box.set_text('')
	app.object_key_box.set_text('')
	app.object_details_label.set_text('Object details\nSelect an object to view details.')
	app.reset_pagination()
	app.update_path_label()
	app.refresh_objects()
}

fn (mut app App) root_click(_ &ui.Button) {
	if app.current_prefix == '' {
		app.set_status('Already at bucket root.')
		return
	}
	app.navigate_to('')
}

fn (mut app App) up_click(_ &ui.Button) {
	if app.current_prefix == '' {
		app.set_status('Already at bucket root.')
		return
	}
	mut path := app.current_prefix
	if path.ends_with('/') { path = path[..path.len - 1] }
	parts := path.split('/')
	if parts.len <= 1 {
		app.navigate_to('')
		return
	}
	parent := parts[..parts.len - 1].join('/') + '/'
	app.navigate_to(parent)
}

fn (mut app App) object_selected(list &ui.ListBox) {
	id, _ := list.selected_item()
	if id == '' { return }
	if id.starts_with('dir:') {
		app.object_details_label.set_text('Object details\nSelect an object to view details.')
		app.navigate_to(id[4..])
		return
	}
	if id.starts_with('obj:') {
		key := id[4..]
		app.object_key_box.set_text(key)
		app.object_key_box.cursor_pos = key.runes().len
		app.object_key_box.insert('')
		app.set_download_path_for_key(key)
		app.show_object_details_loading(key)
		app.set_status('Selected: ${key}')

		// Ask any in-flight details request to stop, then hand the next worker a
		// FRESH channel. Reusing one shared channel here would leave the buffered
		// `true` in place: the new worker's very first cancel check would consume
		// it and return without emitting an event, pinning the panel on
		// "Loading metadata..." forever. The upload/download workers already
		// recreate their cancel channel per job; this brings details in line.
		select {
			app.object_details_cancel <- true {
			}
			else {
			}
		}
		app.object_details_cancel = chan bool{cap: 1}

		job := ObjectDetailsJob{
			endpoint:   app.endpoint.trim_space()
			access_key: app.access_key.trim_space()
			secret_key: app.secret_key.trim_space()
			bucket:     app.bucket.trim_space()
			key:        key
			cancel:     app.object_details_cancel
		}
		spawn object_details_worker(job, app.object_details_events)
	}
}

fn (mut app App) refresh_click(_ &ui.Button) {
	if !app.validate_connection() { return }
	fingerprint := app.current_fingerprint()
	if app.connected_fingerprint != '' && app.connected_fingerprint != fingerprint {
		app.current_prefix = ''
		app.filter_box.set_text('')
		app.object_key_box.set_text('')
		app.object_details_label.set_text('Object details\nSelect an object to view details.')
		app.reset_pagination()
		app.update_path_label()
	}
	app.connected_fingerprint = fingerprint
	app.refresh_objects()
}

// refresh_objects dispatches a listing to a background worker and returns
// immediately. The window therefore keeps repainting while a slow bucket is
// being listed; the previous synchronous `client.list()` froze the whole UI
// until the request came back.
//
// Every dispatch bumps `list_request_id`, and `apply_list_event` drops replies
// whose id no longer matches. Without that, a slow listing could land after a
// newer one (a page change, a navigation, a post-upload refresh) and overwrite
// it with stale contents.
fn (mut app App) refresh_objects() {
	if !app.validate_connection() { return }
	app.update_path_label()
	app.update_page_label()
	app.set_status('Loading page ${app.page_index + 1} of ${browser_path(app.current_prefix)}...')
	app.list_request_id++
	app.list_in_flight = true
	job := ListJob{
		endpoint:   app.endpoint.trim_space()
		access_key: app.access_key.trim_space()
		secret_key: app.secret_key.trim_space()
		bucket:     app.bucket.trim_space()
		prefix:     app.current_prefix
		token:      app.current_page_token()
		request_id: app.list_request_id
	}
	spawn list_worker(job, app.list_events)
}

fn list_worker(job ListJob, events chan ListEvent) {
	client := s3.new_client(s3.Credentials{
		endpoint:          job.endpoint
		access_key_id:     job.access_key
		secret_access_key: job.secret_key
		bucket:            job.bucket
	})
	result := client.list(s3.ListOptions{
		prefix:             job.prefix
		continuation_token: job.token
		delimiter:          '/'
		max_keys:           1000
	}) or {
		events <- ListEvent{
			request_id:    job.request_id
			error_message: err.msg()
		}
		return
	}
	mut entries := []ObjectEntry{}
	for common in result.common_prefixes {
		name := relative_browser_name(common.prefix, job.prefix)
		entries << ObjectEntry{
			key:     common.prefix
			display: '[DIR] ${name}'
			is_dir:  true
		}
	}
	for object in result.objects {
		if job.prefix != '' && object.key == job.prefix {
			continue
		}
		mut name := relative_browser_name(object.key, job.prefix)
		if name == '' { name = object.key }
		entries << ObjectEntry{
			key:     object.key
			display: '${name}    ${object.size} bytes    ${object.last_modified}'
			is_dir:  false
		}
	}
	events <- ListEvent{
		request_id:   job.request_id
		entries:      entries
		is_truncated: result.is_truncated
		next_token:   if result.is_truncated { result.next_continuation_token } else { '' }
	}
}

fn (mut app App) apply_list_event(event ListEvent) {
	if event.request_id != app.list_request_id {
		// A newer listing was dispatched while this one was in flight; its
		// contents are stale, so discard the reply entirely.
		return
	}
	app.list_in_flight = false
	if event.error_message != '' {
		if app.pending_status != '' {
			app.set_status('${app.pending_status} Listing failed: ${event.error_message}')
			app.pending_status = ''
		} else {
			app.set_status('R2 error: ${event.error_message}')
		}
		return
	}
	app.next_page_token = event.next_token
	app.all_objects = event.entries.clone()
	app.render_object_list()
	if event.is_truncated {
		app.set_status('Page ${app.page_index + 1}: ${app.all_objects.len} item(s) in ${browser_path(app.current_prefix)}. Next page available.')
	} else {
		app.set_status('Page ${app.page_index + 1}: ${app.all_objects.len} item(s) in ${browser_path(app.current_prefix)}.')
	}
	if app.pending_status != '' {
		app.set_status(app.pending_status)
		app.pending_status = ''
	}
}

fn object_details_worker(job ObjectDetailsJob, events chan ObjectDetailsEvent) {
	client := s3.new_client(s3.Credentials{
		endpoint:          job.endpoint
		access_key_id:     job.access_key
		secret_access_key: job.secret_key
		bucket:            job.bucket
	})
	if cancel_requested(job.cancel) { return }
	meta := client.stat(job.key) or {
		events <- ObjectDetailsEvent{
			key:           job.key
			error_message: err.msg()
		}
		return
	}
	if cancel_requested(job.cancel) { return }
	events <- ObjectDetailsEvent{
		key:           job.key
		size:          meta.size
		last_modified: meta.last_modified
		etag:          meta.etag
		content_type:  meta.content_type
	}
}

fn upload_worker(job UploadJob, events chan UploadEvent, cancel chan bool) {
	client := s3.new_client(s3.Credentials{
		endpoint:          job.endpoint
		access_key_id:     job.access_key
		secret_access_key: job.secret_key
		bucket:            job.bucket
	})
	if cancel_requested(cancel) {
		events <- UploadEvent{
			kind:    .cancelled
			key:     job.key
			total:   job.total
			message: 'Upload cancelled before transfer started.'
		}
		return
	}
	events <- UploadEvent{
		kind:     .progress
		key:      job.key
		uploaded: 0
		total:    job.total
	}
	opts := s3.PutOptions{
		content_type: 'application/octet-stream'
	}

	if job.total <= upload_chunk_size {
		data := os.read_bytes(job.local_path) or {
			events <- UploadEvent{
				kind:    .failed
				key:     job.key
				total:   job.total
				message: 'Cannot read upload file: ${err.msg()}'
			}
			return
		}
		if cancel_requested(cancel) {
			events <- UploadEvent{
				kind:    .cancelled
				key:     job.key
				total:   job.total
				message: 'Upload cancelled before the single PUT request started.'
			}
			return
		}
		client.put(job.key, data, opts) or {
			events <- UploadEvent{
				kind:    .failed
				key:     job.key
				total:   job.total
				message: 'Upload failed: ${err.msg()}'
			}
			return
		}
		events <- UploadEvent{
			kind:     .completed
			key:      job.key
			uploaded: job.total
			total:    job.total
		}
		return
	}

	mut file := os.open(job.local_path) or {
		events <- UploadEvent{
			kind:    .failed
			key:     job.key
			total:   job.total
			message: 'Cannot open upload file: ${err.msg()}'
		}
		return
	}
	defer { file.close() }

	mut uploader := client.start_multipart(job.key, opts) or {
		events <- UploadEvent{
			kind:    .failed
			key:     job.key
			total:   job.total
			message: 'Cannot start multipart upload: ${err.msg()}'
		}
		return
	}
	mut offset := i64(0)

	for offset < job.total {
		if cancel_requested(cancel) {
			uploader.abort() or {}
			events <- UploadEvent{
				kind:     .cancelled
				key:      job.key
				uploaded: offset
				total:    job.total
				message:  'Multipart upload cancelled.'
			}
			return
		}

		want := if offset + upload_chunk_size > job.total {
			int(job.total - offset)
		} else {
			int(upload_chunk_size)
		}
		mut buffer := []u8{len: want}

		n := file.read_bytes_into(u64(offset), mut buffer) or {
			uploader.abort() or {}
			events <- UploadEvent{
				kind:     .failed
				key:      job.key
				uploaded: offset
				total:    job.total
				message:  'Read error: ${err.msg()}'
			}
			return
		}
		if n <= 0 {
			uploader.abort() or {}
			events <- UploadEvent{
				kind:     .failed
				key:      job.key
				uploaded: offset
				total:    job.total
				message:  'EOF error.'
			}
			return
		}

		uploader.upload(buffer[..n]) or {
			uploader.abort() or {}
			events <- UploadEvent{
				kind:     .failed
				key:      job.key
				uploaded: offset
				total:    job.total
				message:  'Multipart upload failed: ${err.msg()}'
			}
			return
		}
		offset += i64(n)
		events <- UploadEvent{
			kind:     .progress
			key:      job.key
			uploaded: offset
			total:    job.total
		}
	}

	uploader.complete() or {
		uploader.abort() or {}
		events <- UploadEvent{
			kind:     .failed
			key:      job.key
			uploaded: offset
			total:    job.total
			message:  'Cannot finalize multipart upload: ${err.msg()}'
		}
		return
	}
	events <- UploadEvent{
		kind:     .completed
		key:      job.key
		uploaded: job.total
		total:    job.total
	}
}

fn (mut app App) upload_click(_ &ui.Button) {
	if app.upload_active {
		app.set_status('An upload queue is already running.')
		return
	}
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before uploading.')
		return
	}
	if !app.validate_connection() { return }
	mut paths := []string{}
	if app.staged_upload_files.len > 0 {
		paths = app.staged_upload_files.clone()
	} else {
		local_path := app.local_upload.trim_space()
		if local_path == '' {
			app.set_status('Error: no local files are staged.')
			return
		}
		paths << local_path
	}
	paths = unique_file_paths(paths)
	if paths.len == 0 {
		app.set_status('Error: no local files are staged.')
		return
	}
	app.upload_queue.clear()
	app.upload_failed_jobs.clear()
	app.upload_cancel_requested = false
	app.upload_queue_index = 0
	app.upload_completed = 0
	app.upload_failed = 0
	mut target_keys := []string{}
	for path in paths {
		if !os.is_file(path) {
			app.set_status('Upload queue stopped: local file does not exist: ${path}')
			app.upload_queue.clear()
			return
		}
		stat_local := os.stat(path) or {
			app.set_status('Cannot read local file metadata: ${err.msg()}')
			app.upload_queue.clear()
			return
		}
		mut key := ''
		if paths.len == 1 {
			key = app.object_key.trim_space()
			if key == '' { key = app.current_prefix + os.file_name(path) }
		} else {
			key = app.current_prefix + os.file_name(path)
		}
		if key in target_keys {
			app.set_status('Upload queue stopped: multiple local files resolve to the same object key: ${key}')
			app.upload_queue.clear()
			return
		}
		target_keys << key
		app.upload_queue << UploadJob{
			endpoint:   app.endpoint.trim_space()
			access_key: app.access_key.trim_space()
			secret_key: app.secret_key.trim_space()
			bucket:     app.bucket.trim_space()
			key:        key
			local_path: path
			total:      i64(stat_local.size)
		}
	}
	if !app.confirm_remote_overwrite('upload:${target_keys.join('|')}', target_keys) {
		app.upload_queue.clear()
		return
	}
	first_job := app.upload_queue[0]
	app.upload_path_box.set_text(first_job.local_path)
	app.upload_path_box.cursor_pos = first_job.local_path.runes().len
	app.upload_path_box.insert('')
	app.object_key_box.set_text(first_job.key)
	app.object_key_box.cursor_pos = first_job.key.runes().len
	app.object_key_box.insert('')
	app.upload_active = true
	app.upload_progress.val = 0
	app.update_upload_queue_label()
	app.start_current_upload_job()
}

fn discard_partial(path string) {
	if os.exists(path) {
		os.rm(path) or {}
	}
}

fn finish_partial_download(job DownloadJob, expected i64) string {
	stat_part := os.stat(job.partial_path) or {
		discard_partial(job.partial_path)
		return 'Cannot stat partial file: ${err.msg()}'
	}
	if i64(stat_part.size) != expected {
		discard_partial(job.partial_path)
		return 'Downloaded size ${stat_part.size} does not match expected ${expected} bytes'
	}
	os.mv(job.partial_path, job.destination) or {
		discard_partial(job.partial_path)
		return 'Rename error: ${err.msg()}'
	}
	return ''
}

fn download_worker(job DownloadJob, events chan DownloadEvent, cancel chan bool) {
	client := s3.new_client(s3.Credentials{
		endpoint:          job.endpoint
		access_key_id:     job.access_key
		secret_access_key: job.secret_key
		bucket:            job.bucket
	})
	if cancel_requested(cancel) {
		events <- DownloadEvent{
			kind:        .cancelled
			key:         job.key
			destination: job.destination
			message:     'Download cancelled.'
		}
		return
	}
	meta := client.stat(job.key) or {
		events <- DownloadEvent{
			kind:        .failed
			key:         job.key
			destination: job.destination
			message:     'Meta error: ${err.msg()}'
		}
		return
	}
	events <- DownloadEvent{
		kind:        .progress
		key:         job.key
		destination: job.destination
		downloaded:  0
		total:       meta.size
	}
	mut file := os.create(job.partial_path) or {
		events <- DownloadEvent{
			kind:        .failed
			key:         job.key
			destination: job.destination
			message:     'Create error: ${err.msg()}'
		}
		return
	}
	// A missing Content-Length is reported as size 0 by net.s3. Fetch the
	// body so a real object is not saved as an empty file.
	if meta.size == 0 {
		data := client.get(job.key, s3.GetOptions{}) or {
			file.close()
			discard_partial(job.partial_path)
			events <- DownloadEvent{
				kind:        .failed
				key:         job.key
				destination: job.destination
				message:     'Get error: ${err.msg()}'
			}
			return
		}
		write_all(mut file, data) or {
			file.close()
			discard_partial(job.partial_path)
			events <- DownloadEvent{
				kind:        .failed
				key:         job.key
				destination: job.destination
				message:     'Write error: ${err.msg()}'
			}
			return
		}
		file.close()
		finish_error := finish_partial_download(job, i64(data.len))
		if finish_error != '' {
			events <- DownloadEvent{
				kind:        .failed
				key:         job.key
				destination: job.destination
				message:     finish_error
			}
			return
		}
		events <- DownloadEvent{
			kind:        .completed
			key:         job.key
			destination: job.destination
			downloaded:  i64(data.len)
			total:       i64(data.len)
		}
		return
	}
	mut offset := i64(0)
	for offset < meta.size {
		if cancel_requested(cancel) {
			file.close()
			events <- DownloadEvent{
				kind:        .cancelled
				key:         job.key
				destination: job.destination
				downloaded:  offset
				total:       meta.size
			}
			return
		}
		end_offset := if offset + download_chunk_size > meta.size {
			meta.size - 1
		} else {
			offset + download_chunk_size - 1
		}
		data := client.get(job.key, s3.GetOptions{ range: 'bytes=${offset}-${end_offset}' }) or {
			file.close()
			discard_partial(job.partial_path)
			events <- DownloadEvent{
				kind:        .failed
				key:         job.key
				destination: job.destination
				message:     'Get error: ${err.msg()}'
			}
			return
		}
		if !range_body_matches(data.len, offset, end_offset) {
			file.close()
			discard_partial(job.partial_path)
			events <- DownloadEvent{
				kind:        .failed
				key:         job.key
				destination: job.destination
				message:     'Range error: asked for ${expected_range_len(offset, end_offset)} bytes at offset ${offset}, got ${data.len}'
			}
			return
		}
		write_all(mut file, data) or {
			file.close()
			discard_partial(job.partial_path)
			events <- DownloadEvent{
				kind:        .failed
				key:         job.key
				destination: job.destination
				message:     'Write error: ${err.msg()}'
			}
			return
		}
		offset = end_offset + 1
		events <- DownloadEvent{
			kind:        .progress
			key:         job.key
			destination: job.destination
			downloaded:  offset
			total:       meta.size
		}
	}
	file.close()
	finish_error := finish_partial_download(job, meta.size)
	if finish_error != '' {
		events <- DownloadEvent{
			kind:        .failed
			key:         job.key
			destination: job.destination
			message:     finish_error
		}
		return
	}
	events <- DownloadEvent{
		kind:        .completed
		key:         job.key
		destination: job.destination
		downloaded:  meta.size
		total:       meta.size
	}
}

fn write_all(mut file os.File, data []u8) ! {
	mut written := 0
	for written < data.len {
		n := file.write(data[written..])!
		if n <= 0 { return error('short write') }
		written += n
	}
}

fn (mut app App) download_click(_ &ui.Button) {
	if app.download_active {
		app.set_status('A download queue is already running.')
		return
	}
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before downloading.')
		return
	}
	if !app.validate_connection() { return }
	if app.staged_downloads.len == 0 {
		if !app.stage_download(app.object_key, app.download_to) { return }
	}
	app.download_queue.clear()
	app.download_failed_jobs.clear()
	app.download_cancel_requested = false
	app.download_queue_index = 0
	app.download_completed = 0
	app.download_failed = 0
	for item in app.staged_downloads {
		app.download_queue << DownloadJob{
			endpoint:     app.endpoint.trim_space()
			access_key:   app.access_key.trim_space()
			secret_key:   app.secret_key.trim_space()
			bucket:       app.bucket.trim_space()
			key:          item.key
			destination:  item.destination
			partial_path: '${item.destination}.part'
		}
	}
	app.download_active = true
	app.download_progress.val = 0
	app.update_download_queue_label()
	app.start_current_download_job()
}

fn (mut app App) copy_click(_ &ui.Button) {
	if !app.validate_connection() { return }
	app.dispatch_copy(false)
}

fn (mut app App) move_click(_ &ui.Button) {
	if !app.validate_connection() { return }
	app.dispatch_copy(true)
}

// dispatch_copy validates a copy/move request and hands it to a background
// worker. It performs no network I/O itself, so clicking Copy or Move returns
// immediately and the window keeps repainting during the transfer.
fn (mut app App) dispatch_copy(delete_source bool) {
	src := app.object_key.trim_space()
	dst := app.dest_key.trim_space()

	if src == '' {
		app.set_status('Error: source key is empty.')
		return
	}
	if dst == '' {
		app.set_status('Error: target key is empty.')
		return
	}
	if src == dst {
		app.set_status('Error: source and target are identical.')
		return
	}
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before copying or moving.')
		return
	}
	token := if delete_source { 'move:${src}->${dst}' } else { 'copy:${src}->${dst}' }
	if !app.confirm_remote_overwrite(token, [dst]) {
		return
	}

	app.copy_active = true
	if delete_source {
		app.set_status('Moving/Renaming ${src} to ${dst}...')
	} else {
		app.set_status('Copying ${src} to ${dst}...')
	}
	job := CopyJob{
		endpoint:      app.endpoint.trim_space()
		access_key:    app.access_key.trim_space()
		secret_key:    app.secret_key.trim_space()
		bucket:        app.bucket.trim_space()
		src_key:       src
		dst_key:       dst
		delete_source: delete_source
	}
	spawn copy_worker(job, app.copy_events)
}

// copy_object streams the source object to the destination in bounded chunks:
// a ranged GET of at most `copy_chunk_size`, immediately handed to the next
// multipart part. Peak memory is a small multiple of one chunk instead of
// 2-3x the whole object, which is what previously let a large copy exhaust RAM
// (and OOM the process) on a 4 GiB machine.
//
// Returns an error message on failure ('' on success) so the caller has a
// single place to emit the terminal event.
fn copy_object(client s3.Client, job CopyJob, total i64, content_type string, events chan CopyEvent) string {
	opts := s3.PutOptions{
		content_type: content_type
	}

	if total <= copy_chunk_size {
		data := client.get(job.src_key, s3.GetOptions{}) or { return 'read failed: ${err.msg()}' }
		client.put(job.dst_key, data, opts) or { return 'write failed: ${err.msg()}' }
		return ''
	}

	mut uploader := client.start_multipart(job.dst_key, opts) or {
		return 'cannot start multipart upload: ${err.msg()}'
	}
	mut offset := i64(0)
	for offset < total {
		want := if offset + copy_chunk_size > total {
			int(total - offset)
		} else {
			int(copy_chunk_size)
		}
		range_header := 'bytes=${offset}-${offset + i64(want) - 1}'
		chunk := client.get(job.src_key, s3.GetOptions{
			range: range_header
		}) or {
			uploader.abort() or {}
			return 'read failed at offset ${offset}: ${err.msg()}'
		}
		if chunk.len == 0 {
			uploader.abort() or {}
			return 'unexpected end of source object at offset ${offset}'
		}
		if chunk.len > want {
			// A compliant server answers a ranged GET with 206 and at most
			// `want` bytes. Anything larger means the Range header was ignored
			// and the whole object came back: uploading it as one part would
			// both duplicate data and defeat the memory bound, so fail closed.
			uploader.abort() or {}
			return 'server ignored the range request at offset ${offset} (asked for ${want} bytes, got ${chunk.len})'
		}
		uploader.upload(chunk) or {
			uploader.abort() or {}
			return 'write failed at offset ${offset}: ${err.msg()}'
		}
		offset += i64(chunk.len)
		// Report after each accepted part so the status line advances during a
		// long copy instead of sitting at 0% until it finishes.
		events <- CopyEvent{
			kind:          .progress
			src_key:       job.src_key
			dst_key:       job.dst_key
			copied:        offset
			total:         total
			delete_source: job.delete_source
		}
	}
	uploader.complete() or {
		uploader.abort() or {}
		return 'cannot finalize multipart copy: ${err.msg()}'
	}
	return ''
}

fn copy_worker(job CopyJob, events chan CopyEvent) {
	client := s3.new_client(s3.Credentials{
		endpoint:          job.endpoint
		access_key_id:     job.access_key
		secret_access_key: job.secret_key
		bucket:            job.bucket
	})
	meta := client.stat(job.src_key) or {
		events <- CopyEvent{
			kind:    .failed
			src_key: job.src_key
			dst_key: job.dst_key
			message: 'cannot read source metadata: ${err.msg()}'
		}
		return
	}
	total := meta.size
	// Preserve the source Content-Type so a copied image/audio object does not
	// silently degrade into application/octet-stream.
	content_type := if meta.content_type.trim_space() == '' {
		'application/octet-stream'
	} else {
		meta.content_type.trim_space()
	}

	// Emit an immediate 0% so the status line reflects the transfer straight
	// away; per-chunk progress follows from copy_object.
	if total > copy_chunk_size {
		events <- CopyEvent{
			kind:          .progress
			src_key:       job.src_key
			dst_key:       job.dst_key
			copied:        0
			total:         total
			delete_source: job.delete_source
		}
	}

	copy_error := copy_object(client, job, total, content_type, events)
	if copy_error != '' {
		events <- CopyEvent{
			kind:    .failed
			src_key: job.src_key
			dst_key: job.dst_key
			total:   total
			message: copy_error
		}
		return
	}

	mut warning := ''
	if job.delete_source {
		client.delete(job.src_key) or {
			warning = 'Copied successfully, but failed to delete original: ${err.msg()}'
		}
	}
	events <- CopyEvent{
		kind:          .completed
		src_key:       job.src_key
		dst_key:       job.dst_key
		copied:        total
		total:         total
		delete_source: job.delete_source
		message:       warning
	}
}

fn (mut app App) apply_copy_event(event CopyEvent) {
	match event.kind {
		.progress {
			percent := progress_percent(event.copied, event.total)
			verb := if event.delete_source { 'Moving' } else { 'Copying' }
			app.set_status('${verb} ${event.src_key} — ${percent}% (${mib_text(event.copied)} / ${mib_text(event.total)})')
		}
		.completed {
			app.copy_active = false
			app.dest_key_box.set_text('')
			if event.delete_source {
				app.object_key_box.set_text('')
				app.object_details_label.set_text('Object details\nSelect an object to view details.')
			}
			app.pending_status = if event.message != '' {
				'Move warning: ${event.message}'
			} else if event.delete_source {
				'Successfully moved/renamed to ${event.dst_key}'
			} else {
				'Successfully copied to ${event.dst_key}'
			}
			app.refresh_objects()
		}
		.failed {
			app.copy_active = false
			app.pending_status = if event.delete_source {
				'Move failed: ${event.message}'
			} else {
				'Copy failed: ${event.message}'
			}
			app.refresh_objects()
		}
	}
}

fn (mut app App) delete_click(_ &ui.Button) {
	if app.writes_blocked() {
		app.set_status('Wait for the active transfer to finish before deleting.')
		return
	}
	if !app.validate_connection() { return }
	key := app.object_key.trim_space()
	if key == '' {
		app.set_status('Error: object key is empty.')
		return
	}
	if app.delete_confirm.trim_space() != 'DELETE' {
		app.set_status('Type DELETE before deleting an object.')
		return
	}
	app.set_status('Deleting ${key}...')
	client := app.new_s3_client()
	client.delete(key) or {
		app.set_status('Delete failed: ${err.msg()}')
		return
	}
	app.delete_box.set_text('')
	app.object_key_box.set_text('')
	app.object_details_label.set_text('Object details\nSelect an object to view details.')
	app.reset_pagination()
	app.pending_status = 'Deleted: ${key}'
	app.refresh_objects()
}
