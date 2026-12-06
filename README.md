# 知音（ArchCross Attune）

專為 macOS 打造的智慧注音輸入法，基於 MIT 授權之[小麥注音輸入法（McBopomofo）](https://github.com/openvanilla/McBopomofo)開發，保留其經典選字引擎與流暢輸入手感，並針對日常中文打字習慣加入多項現代化增強功能。

知音採用獨立的系統識別碼（`com.archcross.inputmethod.Attune`）與使用者詞庫目錄（`~/Library/Application Support/Attune`），可與既有小麥注音並存安裝，互不覆蓋設定與詞庫。

## 特色功能

### 1. Shift 鍵單擊切換中英文
- 左右 `Shift` 鍵單擊（按下並放開，期間無搭配其他按鍵）即可快速切換中英文模式。
- 內建滑鼠操作防誤觸機制，拖曳或點擊滑鼠時搭配按住 `Shift` 會自動忽略。
- 切換模式時於輸入游標旁短暫顯示「中／英」提示，約 0.8 秒後自動隱藏。
- 可於「知音偏好設定 → 一般」開關此功能，亦可從輸入法選單直接切換「英文模式」。

### 2. 組字中 `Shift + Enter` 送出並換行
- 於組字狀態按下 `Shift + Enter`，會直接送出目前組字區文字，並將換行鍵交給應用程式執行換行，方便在通訊軟體或對話框快速換行輸入。
- 可於「知音偏好設定 → 一般」開關「組字中送出文字並換行」。

### 3. 裝置端 AI 同音字自動校正（Apple FoundationModels）
- 透過 Apple 裝置端模型在背景自動修正同音錯別字（例如「在／再」、「的／得／地」、「做／作」等常見混淆），所有輸入文字與注音皆在本機處理，絕不寫入任何日誌或傳送至裝置外。
- 預設關閉，可於「知音偏好設定 → 進階」勾選「自動修正同音錯字（輸入標點或短暫停頓）」啟用；於不支援 Apple Intelligence 或未啟用的環境會自動停用並標明原因。
- 雙重非阻塞觸發時機：
  - **句讀標點觸發**：輸入 `，。？！；：` 時，背景校正標點前尚未檢查過的注音區段（至少 2 字）。
  - **短暫停頓觸發**：不輸入標點時，組字區有至少 4 個未校正的純注音字且停頓約 0.6 秒無新輸入，自動在背景進行校正；停頓校正過的相同句子若隨後補敲標點，系統會自動略過，避免重複推論。
- 多重安全護欄：
  - **不阻塞打字**：背景非同步推論，逾時約 1 秒自動放棄；若使用者正在拼下一個字的注音尚未完成聲調，結果會暫存並於該字組字完成後補套用；按下 `Enter` 送出或清空組字時立即取消未完成請求。
  - **嚴格詞庫驗證與多字詞保護**：模型輸出字數必須與原句完全一致，且每個修正字皆須為該位置注音在詞庫中的合法候選字，任一條件不符即整段丟棄；修正多字詞內單字時會同步鎖定同詞未改動字元並核對結果，確保相鄰字元無漂移且維持原游標位置。
  - **手動選字永遠優先**：經選字窗或 `Tab` 手動選定過的字詞位置受到保護，AI 校正不會覆寫使用者手動選擇，亦不寫入使用者學習紀錄。
  - 實際修改文字後，游標旁會短暫閃現「AI 已校正」提示。

## 系統需求

- **執行環境**：macOS 13.0 以上版本（AI 同音字校正功能需於 macOS 26 以上且啟用 Apple Intelligence 的 Mac 上運作）。
- **自行編譯環境**：
  - macOS 26 以上版本
  - Xcode 26 以上版本
  - Python 3.9 以上版本

## 建置與安裝

1. 使用 Xcode 開啟 `McBopomofo.xcodeproj`，選擇 `McBopomofoInstaller`（Release）建置後執行產出的 `AttuneInstaller.app`。
2. 或透過終端機執行建置與單元測試：

```bash
# 建置 Release 安裝程式
xcodebuild -project McBopomofo.xcodeproj -scheme McBopomofoInstaller -configuration Release -derivedDataPath /tmp/attune-derived-installer build

# 執行單元測試
xcodebuild -project McBopomofo.xcodeproj -scheme McBopomofo -configuration Debug -derivedDataPath /tmp/attune-derived test
```

> 提示：macOS 會限制同一次登入階段內強制終止輸入法進程的次數。若重複更新安裝後發現新版未生效，登出目前帳號再重新登入即可。

## 致謝與授權

本專案衍生自 OpenVanilla 的[小麥注音輸入法（McBopomofo）](https://github.com/openvanilla/McBopomofo)，完整第三方元件致謝請見 [ACKNOWLEDGEMENTS.md](ACKNOWLEDGEMENTS.md)。

本專案依 MIT License 釋出，詳細授權條款請見 [LICENSE.txt](LICENSE.txt)。
