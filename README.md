# 知音（ArchCross Attune）

**Mac 上的 AI 智慧注音輸入法。** 照平常的速度打字，AI 會在背景找出錯字：有把握的直接改好，沒把握的先問你。

- **邊打邊改錯字**：同音字、按錯鍵、英文拼字都會檢查，繼續打字也不會中斷。
- **越用越懂你**：記住你選過的字，下次前後文相同時直接打對。
- **文字留在你的 Mac**：使用 Mac 內建的 Apple 裝置端模型，打的字不會上傳，沒有網路也能校正。
- **免費、原始碼公開**：不需要帳號。

[**免費下載**](https://github.com/Archcross/attune/releases/latest)｜[功能介紹](https://archcross.com/tools/attune/)｜[安裝步驟](#下載與安裝)

支援 macOS 13 以上。AI 校正需要 macOS 26 以上，並開啟 Apple Intelligence。

## 特色功能

### 1. 裝置端 AI 文字校正

- 可於「知音偏好設定 → AI 與學習」開關「輸入標點或停頓時校正錯字」。輸入句讀標點，或在組字區停頓約 0.6 秒，即可觸發背景校正。同一片段會略過重複推論，依句長超過 1.8 至 2.5 秒會放棄。
- 有詞彙或上下文支持的中文同音、聲調、常見近音與標準大千相鄰鍵錯字，通過詞庫驗證後可自動校正。套用時游標旁會顯示「AI 已校正」，改掉的字會標上黃底，2 秒後淡出。
- 跨讀音用詞、組字區內的英文拼字、原位標點更正，以及把握度較低的修改，會在游標旁顯示建議。建議出現後，單獨短按並放開左或右 `⌥` 或按 `⌥ + Enter` 即可採納。按 `Esc` 關閉建議，按 `Enter` 則以原文送出。`Tab` 與 `Shift + Tab` 可照常循環候選字。
- 繼續打字不會中斷檢查。前一段還在檢查時，後面的句段會排隊；建議會留在游標旁，要改的字下方保留波浪線，直到採納、關閉、送出或改動那段文字。顯示 10 秒仍未處理就自動收起，文字維持原樣。同時有多個建議時，一次顯示一個，處理完再顯示下一個。
- AI 改成不同讀音的字後，把游標移回去選字，清單會先列出原本打的讀音，選了就改回原本的注音；按一下 `Tab` 也會回到原本的字。AI 換上的讀音排在後面，仍可選。AI 增減字數的修改不適用。
- 組字中若無待採納建議，按下 `⌥ + Enter` 可立即手動校對目前整段組字區。
- 中文錯字由程式依實際按下的注音與詞庫列出讀音相同或相近的句子（聲調、相鄰鍵、模糊音、多按或漏按一個符號），再由模型挑出最通順的一句。否定詞、數字、「的／得／地」、把「再」改成「在」與改動超過三個字時只顯示建議。計畫／計劃、他／她等通用或無從判斷的寫法沿用原字。
- 候選句沒有更好的選擇時，模型再依組字片段的意思提出錯別字、拼字及標點更正。能定位且通過詞庫驗證的明顯中文漏字也會顯示為游標旁建議。校正保留原意與空白，並保護手動選字、使用者詞條、網址和程式碼。長組字在句讀或停頓時檢查近期片段。Shift 單擊切換的英文直出沿用原有輸入流程。
- Apple Foundation Models 在 Mac 上處理輸入文字，再由程式以注音與詞庫核對修改，校正過程只記錄匿名事件及耗時。功能預設開啟，需要 macOS 26 以上且已啟用 Apple Intelligence；條件不符時不會執行，其餘輸入功能照常使用。

### 2. AI 個人詞彙學習

- 手動選過的字，或按 `⌥` 採納的 AI 建議，送出後會記住該詞與前後接的詞。下次前後文相同時直接打對，選越多次越優先。沒選過的字、按 `Esc` 取消的內容與密碼欄位不學。
- 學過的詞，AI 只提出建議，不會自動改掉。改選另一個字時，舊的字會降低分量。候選字的排列順序不變。
- 只儲存詞與次數，不儲存整句，也不傳送到裝置以外的地方。檔案位於 `~/Library/Application Support/com.archcross.inputmethod.Attune/learned-words.txt`，只有目前使用者可讀寫。
- 預設開啟，可於「知音偏好設定 → AI 與學習」關閉或清除學習紀錄。

### 3. 補強口語與現代用語的詞庫

- 以小麥注音詞庫為基礎，新增約三千個口語、職場、科技、金融與生活用語。
- 只輸出繁體中文。詞庫不收簡體字，選字與 AI 建議都不會出現；人名常用的罕用字仍保留。
- 產生詞庫時混合書面與口語的詞頻，並調整常單獨使用的字的順位，例如「做」先於「作」、「像」先於「相」。
- 選字時參考前後的詞。同樣的讀音，「吸塵器按的」選「按」，「這個案的進度」選「案」。搭配資料約 66 萬組，隨程式附上，不需要 Apple Intelligence。手動選過的字與使用者詞條不受影響。

### 4. Shift 鍵單擊切換中英文
- 左右 `Shift` 鍵單擊（按下並放開，期間無搭配其他按鍵）即可快速切換中英文模式。
- 內建滑鼠操作防誤觸機制，拖曳或點擊滑鼠時搭配按住 `Shift` 會自動忽略。
- 切換模式時於輸入游標旁短暫顯示「中／英」提示，約 0.8 秒後自動隱藏。
- 可於「知音偏好設定 → 基本」開關此功能。

### 5. 組字中 `Shift + Enter` 送出並換行
- 於組字狀態按下 `Shift + Enter`，會直接送出目前組字區文字，並將換行鍵交給應用程式執行換行，方便在通訊軟體或對話框快速換行輸入。
- 可於「知音偏好設定 → 基本」開關「組字中送出文字並換行」。

### 6. 打不出中文時說明原因

- macOS 有密碼保護機制（安全輸入），開啟時所有第三方輸入法都收不到按鍵。有些 App 離開密碼欄後沒有關閉它，其他 App 就打不出中文。
- 知音發現保護卡在別的 App 時，右上角會顯示是哪個 App、該怎麼處理，選單列也會出現「知音暫停」，恢復後自動消失。正常輸入密碼時不會提示。
- 只讀取保護是否開啟與開啟它的 App 名稱，不讀取按鍵，也不留紀錄。

### 7. 檢查更新

- 每天最多一次，從 GitHub 下載版本資訊檔並與目前版本比較。有新版時顯示通知，由你決定是否前往下載頁；按「以後再說」會隔 7 天再提醒。
- 檢查時只下載檔案，不送出輸入內容或使用紀錄。
- 預設開啟，可於「知音偏好設定 → 基本」關閉，或按「立即檢查」。

## 系統需求

- **執行環境**：macOS 13.0 以上版本（AI 文字校正功能需於 macOS 26 以上且啟用 Apple Intelligence 的 Mac 上運作）。
- **自行編譯環境**：
  - macOS 26 以上版本
  - Xcode 26 以上版本
  - Python 3.9 以上版本

## 下載與安裝

### 用終端機安裝

打開「終端機」，貼上這一行並按 Enter：

```bash
curl -fsSL https://raw.githubusercontent.com/Archcross/attune/main/install.sh | bash
```

完成後依系統提示啟用知音。沒有出現提示時，到「系統設定 → 鍵盤 → 輸入方式」加入「知音」。更新時再執行同一行。

這一行會從 [Releases](https://github.com/Archcross/attune/releases/latest) 下載最新版，不需要管理者密碼，也不必到「隱私權與安全性」放行。知音沒有經過 Apple 公證，執行前可以先看[腳本內容](install.sh)。

### 下載安裝程式

1. 到 [Releases](https://github.com/Archcross/attune/releases/latest) 下載 `Attune-版本.zip`，解壓縮後雙按 `AttuneInstaller.app`。
2. 知音沒有經過 Apple 公證，第一次打開會被 macOS 擋下，先按「完成」。
3. 選擇「蘋果」選單 >「系統設定」>「隱私權與安全性」，往下捲到「安全性」，在 AttuneInstaller 那一行按「打開」，再按「強制打開」並輸入登入密碼。這個按鈕在嘗試打開後約一小時內才會出現。
4. 在安裝程式按「同意並安裝」，再依系統提示啟用知音。沒有出現提示時，到「系統設定 → 鍵盤 → 輸入方式」加入「知音」。

安裝程式會把知音放到 `~/Library/Input Methods`，並清除這一份的隔離標記（macOS 對下載檔案加上的標記），讓系統能啟動它。更新時重複相同步驟即可。

兩種方式裝的是同一份知音，更新時設定、使用者詞庫與學習紀錄都會保留。如果更新後有 App 打不出字，重開那個 App。

知音可以和小麥注音同時安裝。兩者的系統識別碼（`com.archcross.inputmethod.Attune`）與使用者詞庫目錄（`~/Library/Application Support/Attune`）分開，設定與詞庫互不覆蓋。

步驟 2、3 依照 Apple 的說明〈[打開未識別開發者的 Mac App](https://support.apple.com/zh-tw/guide/mac-help/mh40616/mac)〉。

## 自行建置

1. 使用 Xcode 開啟 `Attune.xcodeproj`，選擇 `AttuneInstaller`（Release）建置後執行產出的 `AttuneInstaller.app`。
2. 或透過終端機執行建置與單元測試：

```bash
# 建置 Release 安裝程式
xcodebuild -project Attune.xcodeproj -scheme AttuneInstaller -configuration Release -derivedDataPath /tmp/attune-derived-installer build

# 執行單元測試
xcodebuild -project Attune.xcodeproj -scheme Attune -configuration Debug -derivedDataPath /tmp/attune-derived test
```

3. 產生發布檔。每次發版先更新 `Source/UpdateDescription.plist` 的更新說明，再執行：

```bash
# 版本號與建置編號各加 1（例如 0.1 → 0.2）
Source/Tools/bump-version.sh

# 建置並產生安裝檔
Source/Tools/package-release.sh
```

產出的 `Attune-版本.zip` 與 `attune-update.plist` 都要上傳到同一個 GitHub Release，且不可標為 pre-release，否則已安裝的知音查不到新版。

> 提示：macOS 會限制同一次登入階段內強制終止輸入法進程的次數。若重複更新安裝後發現新版未生效，登出目前帳號再重新登入即可。

## 致謝與授權

知音以 OpenVanilla 的[小麥注音輸入法（McBopomofo）](https://github.com/openvanilla/McBopomofo)為基礎開發，沿用它的選字引擎。感謝原作者與所有貢獻者。完整第三方元件致謝請見 [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md)。

本專案依 MIT License 釋出，詳細授權條款請見 [LICENSE.txt](LICENSE.txt)。
