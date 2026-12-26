# Truffly privacy on macOS

This describes the native v0.1.0-beta.1 app and its bundled helper. The optional Python evaluation worker, legacy Tauri shell and website are outside this scope.

## What leaves the Mac

Truffly reads the folders you select and runs text, image and audio embedding and search locally. The native app has no built-in analytics, diagnostic upload or automatic update check. It does not send your documents, vectors or queries to a hosted search service.

- Model setup can contact Hugging Face over HTTPS for [two GGUF files at a fixed revision](https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/tree/bfcd298762cc34d0357ece5ebdd31791a3a374d8). Hugging Face and its delivery providers can see your IP address, request timing, model names and byte ranges. The downloader allows HTTPS redirects to huggingface.co and its subdomains and subdomains of hf.co. It disables cookie and credential storage. You can supply the files locally. Truffly checks sizes and SHA-256 hashes before loading the models.
- Reading cloud-only files or making cloud thumbnails can cause macOS or your storage provider to download content. Network drives also generate traffic. Choose local folders for offline use.
- Opening results hands files or paths to Finder, editors or other apps. Searching inside a document may pass search text to its viewer. Those apps and macOS have separate privacy settings.

## Local data

The default location is `~/Library/Application Support/Truffly/`. In Finder, press Shift-Command-G and paste that path.

- `index.noindex/` contains the search database, optional code and thumbnail databases, SQLite sidecar files, and helper logs. The index can contain paths, metadata, extracted text, OCR results and embeddings. Treat it as sensitive as the original files. It has no separate application encryption. New index directories use owner-only permissions on macOS. Check permissions yourself for existing or shared folders.
- `Models/` holds model weights and unfinished downloads. A separate Hugging Face cache may also contain weights.
- macOS preferences store folder choices, exclusions, settings, up to 20 recent panel searches, pinned queries and pinned file paths. Private mode pauses new history and pins. It does not remove existing entries or stop indexing.
- Processing may create temporary media in the macOS temporary directory. An interrupted run can leave scratch files. A watchdog recovery note in the index can contain the last file path until the helper consumes it.

## Diagnostics

Helper logs such as `indexer.log`, `worker.log` and `worker-query.log` may include paths and error details. Detailed app logging to `app.log` and standard error is off by default. Launching with `TRUFFLY_DEBUG_LOG=1` enables it and may record search terms, filenames and folder paths even in private mode. Older logs remain until removed.

For support, start with the app version, macOS version and steps using dummy files. Review and redact any excerpts before sharing. Never attach the whole index. macOS crash reports and backups are managed separately.

## Delete data or uninstall

1. To forget recent panel searches, choose **Clear History** in the history menu. Unpin saved searches and files separately.
2. Note any custom index or model locations. Quit Truffly completely and let its helpers exit before deleting files.
3. To clear the default index and its logs, move `index.noindex` to Trash, including its sidecars. To remove downloaded models too, remove `Models`. To remove all default app support data, move the entire Truffly support folder to Trash. Relaunching with folders configured can rebuild the index and prompt for models.
4. To reset preferences, including history and pins, run `defaults delete io.github.savourylie.Truffly` in Terminal while the app is closed. Custom development defaults suites are separate.
5. To uninstall, remove Truffly from Login Items if present, move Truffly.app to Trash and revoke any permissions granted in System Settings under Privacy & Security. Empty Trash when ready.

For custom locations, remove only Truffly-created files. Keep your source folders, unrelated DigUp data and shared model caches. These steps do not erase independent backups, provider copies or system diagnostics.
