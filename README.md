<p align="center"><img src="docs/logo.png" width="128" alt="Truffly"></p>
<h1 align="center">Truffly</h1>
<p align="center"><strong>Find what you barely remember.</strong><br>macOS 14+ · Private alpha · 0.1.0</p>

Remember a detail but forgot the filename? Press **⌥ ⇧ ⌘ Space** and describe what you remember. Truffly searches the folders you choose for photos, documents, audio and video clips, and code.

<p align="center"><img src="docs/truffly-welcome.png" width="480" alt="Truffly welcome screen"></p>

## Run Truffly on your Mac

Install the full Xcode app with Swift 6.2 or later and either CMake or uv. The first build needs an internet connection to fetch llama.cpp.

```sh
./build.sh
open build.noindex/Truffly.app
```

Start with a small local folder. Truffly downloads an AI model of about 865 MB on first use. Indexing and search run on your Mac. Your cloud provider may download files that are only available online.

Truffly uses its own preferences and stores its data in `~/Library/Application Support/Truffly`. If you also use DigUp, build a separate index for Truffly. This alpha uses local signing. Public installers and automatic updates are not available yet.

## Cloud thumbnails

In **Settings → Folders**, enable cloud indexing and local thumbnails to save small previews while indexing. Cloud indexing can download files as soon as you enable it.

To add previews for previously indexed files, choose **Fill missing thumbnails…**. Truffly checks metadata and estimates the number and total size of missing files before asking you to download them. Retries and changes to your files can affect actual traffic.

Pause indexing or stop the task to release temporary downloads. A change to your folder selection, exclusions, power restrictions or indexing schedule can also stop the task. Run it again to pick up missing previews.

## Development and testing

After building, run `swift test` and `scripts/check-truffly.sh`. To test indexing and search in a temporary directory, pass the path to your model folder as the first argument to the script.

[Design guide](DESIGN.md) · [Icon generation](Resources/AppIcon/README.md) · [Website](website/index.html) · [Development plan](docs/truffly-independence.md)

## Credits

Truffly is independently maintained and derived from [DigUp](https://github.com/ARahim3/DigUp) by Abdur Rahim. [MIT license](LICENSE) · [Third-party acknowledgements](Resources/Acknowledgements.txt). Search uses Google EmbeddingGemma 2 and llama.cpp.
