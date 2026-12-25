# Truffly 獨立維護計畫

規劃基準為 2026-12-25 的 local/cloud-integrated（bac411d），上游 main 為 dc2651a。以下保留原始規劃，實際進度見下方紀錄。

首版目標是讓使用者同時安裝 DigUp 和 Truffly，能以自己的檔案驗證搜尋品質，隨時退回 DigUp。第一版只發行 macOS，保留其他平台原始碼。先沿用搜尋引擎與 Swift 模組名稱，避免改名干擾上游修補和效能比較。

## 2026-12-25 本機驗收紀錄

- 已建立私人倉庫 savourylie/Truffly，main 保留整合歷史。原始版本保存在本機 truffly-baseline-bac411d。發布流程停用，維持 CI。尚未進行公開發行前的完整歷史與授權審查。
- macOS 0.1.0 build 1（內測）使用 io.github.savourylie.Truffly，快捷鍵 ⌥⇧⌘Space。開發腳本使用獨立 defaults suite 和 .dev/truffly；若需要獨立開發版 Bundle ID，以 BUNDLE_ID=io.github.savourylie.Truffly.dev ./build.sh 建置。保留原圖示至品牌階段。
- 上游 dc2651a 通過 118 項、整合版 bac411d 通過 149 項、Truffly 通過 150 項測試。乾淨的原始碼匯出版本沿用已建置的 Vendor/llama 靜態庫，成功打包及 ad-hoc 簽署。未重新編譯第三方庫。
- 兩個 App 同時使用隔離測試設定與模型副本啟動，各自完成兩份樣本索引、註冊不同快捷鍵並正常退出。Truffly 選單無更新入口。CLI 預設路徑確認為 Truffly/index.noindex。上游、原本機 release 和 Truffly 搜尋 sleeping cat 均以 cat.txt 為首筆，兩份文字索引各約 5 秒。樣本只供功能驗證，無法推論大型索引效能。
- 重跑方式為 ./build.sh 後執行 scripts/check-truffly.sh，附加模型資料夾路徑可測試搜尋。尚未驗證正式安裝、移除、登入項目與拒絕權限情境。

## 1　保存開發成果，建立獨立版本線

- [ ] 確認工作樹和 Vendor/llama.cpp 狀態，以本機整合分支的完整 SHA 建立本地基準標籤。先確認 11 個額外提交都要公開，檢查歷史中的私人路徑、測試資料和憑證。
- [ ] 在同一部 Mac 依 .github/workflows/ci.yml 建置 llama、跑 swift build -c release 和 swift test。分別記錄上游與整合版原有失敗、同一測試集的搜尋結果、索引耗時及磁碟用量。
- [ ] 建議另建空白 savourylie/Truffly，保留提交歷史，以整合版為 main。保留原 fork 供回饋上游，將 ARahim3/DigUp 設為 upstream。只推選定分支，不鏡像舊 tags、Releases 或私有分支。首次推送前先完成工作流程檢查。
- [ ] 保留 macOS CI，先停用或改寫 homebrew.yml、packages.yml、website.yml 的發布動作。檢查 issue 範本與安全通報入口。以全新 checkout 重跑建置，確認 Vendor 依賴可重現。

## 2　讓兩個 App 安全共存

| 範圍 | 修改位置與做法 | 驗收 |
| --- | --- | --- |
| App 身分 | Resources/Info.plist、build.sh、scripts/dev-run.sh、DebugHooks.swift。產物改為 Truffly.app，執行檔與 plist 一致。暫定 io.github.savourylie.Truffly，開發版加 .dev，簽章前確認可註冊 | 同時啟動、退出、重跑開發腳本都不會停止另一款 App |
| 資料 | AppSettings.swift 與 DigUpKit/Platform/Portable.swift 統一使用 ~/Library/Application Support/Truffly，核對 ModelFiles.installed、CLI、worker、日誌和環境變數 | GUI 和 CLI 指向同一份新索引，兩款 App 的設定與可寫資料互不影響 |
| 系統整合 | 分開 defaults、登入項目、除錯剪貼簿和檔案權限。處理 Cmd+Shift+Space 已被使用的情況，提供重新指定入口 | 快捷鍵衝突有提示，拒絕資料夾權限仍可重新選擇 |
| 更新 | 首次啟動前移除上游 SUFeedURL、SUPublicEDKey，於 Updates.swift 停用 Sparkle 啟動與手動檢查入口 | 離線可啟動，連網觀察不到上游更新請求 |

**資料遷移策略**　首版預設全新設定，重新選資料夾並建立索引。先設定排除規則，再開始掃描。明示重建所需空間及可能的雲端下載，預設先用本機資料夾測試。不得直接開啟舊版可寫資料庫、沿用舊版授權或刪除舊模型。後續若加入匯入，只複製使用者勾選的設定，模型先驗證版本與校驗碼。移除 Truffly 後，DigUp 應可直接使用原資料。

## 3　內測版 0.1.0-alpha.1

- [ ] 更新圖示、選單、首次使用流程、權限說明、設定、關於頁、錯誤訊息、CLI 說明及 README。保留 LICENSE 原始聲明，在關於頁及 README 標示源自 DigUp、獨立維護。核對 scripts/notices.py、模型與隨附二進位檔的授權和散布條件。
- [ ] 用固定本機樣本比對兩版搜尋結果。涵蓋中文輸入法組字、文字與圖片搜尋、檔案修改及刪除、重開後增量索引。記錄搜尋延遲和記憶體，若有退步先定位原因。
- [ ] 將雲端修改獨立驗收。以可丟棄的測試資料夾模擬慢速、斷線、單檔失敗、停止及重啟。確認縮圖可補齊、停止後下載確實結束、已修改或原已下載的檔案不被清除。未通過前關閉相關自動處理。
- [ ] 在 DigUp 關閉時比對測試前後舊設定與索引檔案校驗碼，再做雙開與移除測試。驗收失敗就停止散布，保留舊版與測試紀錄。

## 4　公開測試版 0.1.0-beta.1

- [ ] 確認名稱、發布帳號與支援入口。改寫 scripts/release.sh 的 App、DMG 路徑和版本來源，以自己的 Developer ID 簽署、公證及裝訂票證，在乾淨帳號驗證下載和 Gatekeeper 首次啟動。
- [ ] 先以手動下載 DMG 發行。自動更新另開工作項目，產生獨立 Sparkle 金鑰，私鑰留在安全的簽署環境。重建 appcast.xml，修改 scripts/appcast.py 和 scripts/update-feed.py 的下載來源，不帶入 DigUp 發行紀錄。
- [ ] 啟用更新前測試兩個連續 build 的升級、錯誤簽章拒絕、斷網重試和設定保留。保留上一個已簽署安裝包。若索引格式不相容，退版時用獨立目錄重建。
- [ ] 每月檢視上游及依賴更新，安全修補隨到隨評估。逐筆選取適用變更並跑回歸測試。首版穩定後再評估 Homebrew、Windows、Linux 和內部模組改名。

## 第一個 PR 的邊界

只做基準測試、發布工作流程隔離、App 身分、資料路徑、停用舊更新及共存測試。先用暫時圖示區別兩款 App。不要同時修改搜尋演算法、索引格式或雲端下載策略。完成標準是能在同一台 Mac 上分別建立索引，移除 Truffly 後 DigUp 仍正常運作。
