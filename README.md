<p align="center"><img src="docs/logo.png" width="128" alt="Truffly"></p>
<h1 align="center">Truffly</h1>
<p align="center"><strong>Find what you barely remember.</strong><br>macOS 14+ · Private alpha · 0.1.0</p>

只記得畫面、幾個字，或錄音裡的一句話？按下 **⌥ ⇧ ⌘ Space**，描述你記得的細節。Truffly 會在你選擇的資料夾中搜尋照片、文件、影音片段與程式碼。

<p align="center"><img src="docs/truffly-welcome.png" width="480" alt="Truffly 歡迎畫面"></p>

## 在 Mac 上執行

安裝完整 Xcode（含 Swift 6.2 或更新版本，實際版本以 Package.swift 為準）、CMake 或 uv。首次建置需連網取得 llama.cpp。

```sh
./build.sh
open build.noindex/Truffly.app
```

首次使用會下載約 865 MB 的模型。選擇一個小型本機資料夾試用，索引和搜尋在 Mac 上進行。讀取僅存於雲端的檔案時，雲端服務可能會下載內容。

Truffly 將設定與資料獨立保存於自己的偏好設定網域和 `~/Library/Application Support/Truffly`。與 DigUp 並用時須重新建立索引。目前採本機簽署，沒有公開安裝包或自動更新。

## 開發與驗證

建置後執行 `swift test` 和 `scripts/check-truffly.sh`。另可將模型目錄傳給檢查腳本，測試隔離索引與搜尋。

[品牌規格](DESIGN.md) · [圖示生成](Resources/AppIcon/README.md) · [網站](website/index.html) · [開發計畫](docs/truffly-independence.md)

## Credits

Truffly is independently maintained and derived from [DigUp](https://github.com/ARahim3/DigUp) by Abdur Rahim. [MIT license](LICENSE) · [Third-party acknowledgements](Resources/Acknowledgements.txt). Search uses Google EmbeddingGemma 2 and llama.cpp.
