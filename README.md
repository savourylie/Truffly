<p align="center"><img src="docs/logo.png" width="128" alt="Truffly"></p>
<h1 align="center">Truffly</h1>
<p align="center"><strong>Find what you barely remember.</strong><br>macOS 14+ · Private alpha · 0.1.0</p>

Remember a detail but forgot the filename? Press **⌥ ⇧ ⌘ Space** and describe what you remember. Truffly searches the folders you choose for photos, documents, audio and video clips, and code.

<p align="center"><img src="docs/truffly-welcome.png" width="480" alt="Truffly welcome screen"></p>

**v0.1.0-beta.1 is unreleased.** There is no public installer or automatic update channel. The instructions below build a locally signed development copy.

[FAQ](docs/FAQ.md) · [Troubleshooting](docs/TROUBLESHOOTING.md) · [Changelog](CHANGELOG.md) · [Draft beta notes](docs/v0.1.0-beta.1.md)

## Build and run on macOS 14 or later

Install the full Xcode app with Swift 6.2 or later and either CMake or uv. The first build needs an internet connection to fetch llama.cpp.

```sh
git clone https://github.com/savourylie/Truffly.git
cd Truffly
./build.sh
open build.noindex/Truffly.app
```

## Try your first search

1. Click **Get Started** to begin downloading the model from Hugging Face (about 865 MB). Truffly checks common folders to estimate indexing time.
2. Choose a small local folder containing a few familiar files. Leave cloud indexing off for this test. Choose **Start Indexing** and continue through setup.
3. Choose **Open Search** and type part of a filename. You can search by name while the model downloads.
4. Once the model is ready and files have been indexed, press **⌥ ⇧ ⌘ Space** or choose **Search…** from the Truffly menu. For a folder of travel photos, try describing a scene you know is there, such as “a red suitcase at the station.”

Indexing and search run on your Mac. Your cloud provider may download files that are only available online.

Truffly uses its own preferences and stores its data in `~/Library/Application Support/Truffly`. If you also use DigUp, build a separate index for Truffly.

## Cloud thumbnails

In **Settings → Folders**, enable cloud indexing and local thumbnails to save small previews while indexing. Cloud indexing can download files as soon as you enable it.

To add previews for previously indexed files, choose **Fill missing thumbnails…**. Truffly checks metadata and estimates the number and total size of missing files before asking you to download them. Retries and changes to your files can affect actual traffic.

Pause indexing or stop the task to release temporary downloads. A change to your folder selection, exclusions, power restrictions or indexing schedule can also stop the task. Run it again to pick up missing previews.

## Development and testing

After building, run `swift test` and `scripts/check-truffly.sh`. To test indexing and search in a temporary directory, pass the path to your model folder as the first argument to the script.

[Report a bug](https://github.com/savourylie/Truffly/issues/new/choose) · [Contributing](CONTRIBUTING.md) · [Design guide](DESIGN.md) · [Icon generation](Resources/AppIcon/README.md) · [Website](website/index.html) · [Development plan](docs/truffly-independence.md)

## Credits

Truffly is independently maintained and derived from [DigUp](https://github.com/ARahim3/DigUp) by Abdur Rahim. [MIT license](LICENSE) · [Third-party acknowledgements](Resources/Acknowledgements.txt). Search uses Google EmbeddingGemma 2 and llama.cpp.
