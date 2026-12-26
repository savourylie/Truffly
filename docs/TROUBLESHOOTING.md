# Troubleshooting Truffly on macOS

| Symptom | What to try |
| --- | --- |
| The source build fails | Check that full Xcode is selected and `swift --version` reports 6.2 or later. Install CMake or uv and check network access for the first build. |
| Model download stalled | Check free space and access to Hugging Face. During setup, choose **Retry Now** while waiting for an automatic retry or **Try Again** after a failure. If you already have the matching model files, choose **Use Files…** after a failure. Outside setup, choose **Download the Model** from the Truffly menu if available. |
| The shortcut does nothing | Try **Search…** from the menu bar. If that works, change **Search shortcut** in Settings to avoid a conflict. |
| A folder has no results | Confirm the folder in **Settings → Folders**, check exclusions and verify that macOS allows access under **System Settings → Privacy & Security → Files and Folders**. Reopen Truffly after granting access. Test a known local file after indexing finishes. |
| Indexing stopped | Choose **Resume Indexing** if available. Check power restrictions and the indexing schedule. |
| Cloud previews are missing | Check that the provider is connected. Review [cloud download behavior](../README.md#cloud-thumbnails) before enabling cloud indexing or filling missing thumbnails. |

## Report a reproducible problem

[Open a Truffly bug report](https://github.com/savourylie/Truffly/issues/new/choose). Include the app build or commit, macOS version, steps and expected result. If possible, reproduce with a small folder of non-sensitive files.

For diagnostics, use Finder’s **Go → Go to Folder…** and enter `~/Library/Application Support/Truffly/index.noindex`. Detailed `app.log` logging is off by default. Look for `indexer.log`, `worker.log` or `worker-query.log`. Share only relevant excerpts after removing personal paths, filenames, queries and account details. Never attach the entire index. Keep security reports out of public issues.

[FAQ](FAQ.md) · [Setup](../README.md)
