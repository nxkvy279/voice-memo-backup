# Voice Memo Backup 語音備忘錄備份

macOS 工具，將已同步到 Mac 的 Apple 語音備忘錄批次匯出成原始音訊檔。按一次「開始備份」，App 就會盤點、匯出、校驗並產生 CSV。

## 使用方式

1. 用相同的 Apple 帳號在 iPhone 和 Mac 啟用 iCloud 的「語音備忘錄」，開啟 Mac 的「語音備忘錄」等候錄音同步。
2. 開啟 Voice Memo Backup，選擇備份資料夾。預設位置是 `~/Music/Voice Memo Backup`。
3. 按「開始備份」。完成後可直接開啟備份資料夾或匯出紀錄。

插上傳輸線時，App 會顯示偵測到的 iPhone 或 iPad。**音訊來源是 Mac 本機的語音備忘錄資料庫和音訊。** Finder 檔案共享只會列出開放共享的 App。在已驗證的 iPhone 16 Pro Max 上，USB 的公開錄音目錄是空的。只存在於手機、尚未同步到 Mac 的錄音無法用此 App 匯出。若資料庫有紀錄、音訊仍未下載，App 會列在例外 CSV。App 也可在「匯出選項」指定現有的語音備忘錄資料庫資料夾。 [Apple 的同步說明](https://support.apple.com/zh-tw/guide/iphone/-iph38b91c7af/ios) · [Finder 檔案共享](https://support.apple.com/zh-tw/119585)

## 備份內容

- 原始音訊逐位元組複製，保留 M4A、QTA 等格式及錄音建立時間和修改時間。
- 讀取來源和輸出各自的 SHA-256。支援停止後續傳、重試及略過已校驗的檔案。
- 同名檔案以 `標題 1版.m4a`、`標題 2版.m4a` 等區分。檔案系統無法原樣儲存的標題會列在例外 CSV。
- 選用規則可把日期中的斜線轉成「月、日」、把半形冒號轉成連字號、略過標題含「副本」的錄音，或讓相同位元組及錄音時間的錄音共用一份檔案。這些規則依使用者的選項套用。
- 「最近刪除」預設略過，可在匯出選項開啟。CSV 每次更新為當前來源的盤點結果，之前匯出的音訊仍留在備份資料夾。
- 同磁碟 APFS 可使用寫入時複製。外接磁碟需要足夠的空間，以及能精確保留建立時間與修改時間的檔案系統。 [Apple APFS 說明](https://developer.apple.com/documentation/foundation/about-apple-file-system)

App 在本機唯讀取用語音備忘錄。備份和 CSV 都寫入你選的資料夾，App 沒有網路請求、遙測或自動建立 iPhone 備份的功能。

## 下載或自行建置

App 支援 macOS 13 或更新版本，提供 Apple Silicon 與 Intel Universal 版。[GitHub Releases](https://github.com/nxkvy279/voice-memo-backup/releases) 的初版是預覽版，使用臨時簽章且未經 Apple 公證。macOS 可能會阻擋下載的預覽版。也可以從原始碼在自己的 Mac 建置。 [Apple 的公證說明](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)

建置需要支援 Swift 6 的 Xcode Command Line Tools。

```sh
./scripts/test.sh
./scripts/package.sh 0.1.0
```

完整 App 與 ZIP 會產生在 `dist/`。測試資料為程式現場產生的虛構錄音與 SQLite 資料列。
